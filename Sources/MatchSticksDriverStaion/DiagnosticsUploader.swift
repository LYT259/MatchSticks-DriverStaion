import Foundation
import Network
import DSCore

// MARK: - 诊断记录上传（ADR-0011 第三步）
//
// 约束（安全优先）：
// - 只在未使能时上传。使能瞬间取消在途请求，失能后再续；门由 DSModel 提供（mayUpload）。
// - 队列状态落盘在 Outbox/queue.json，待发的请求体落盘在 Outbox/<id>.msdiag，重启后继续。
// - 失败后按退避重试，网络路径真实变化（断网恢复或可用接口切换）立即唤醒；服务端明确拒绝（4xx，429 除外）的不再重试。
// - 关掉共享 = 取消在途、删光待发。
// - 对用户静默：不弹窗，只有事件日志与设置页的状态行。
// - 压缩、读盘、网络都在后台；只有状态变更回主线程。

enum DiagnosticsTransportError: Error, Equatable {
    case missingBodyFile
}

protocol DiagnosticsTransport: AnyObject {
    /// 发出请求。completion 回 HTTP 状态码（收到响应就算，不论多少）或传输层错误；可在任意线程回调。
    func send(_ request: URLRequest, body: Data, completion: @escaping (Result<Int, Error>) -> Void) -> any DiagnosticsCancelable
    /// 可选后台文件读发路径：返回非 nil 表示由传输层自行在后台读取 bodyFile 后发送，不在 @MainActor 上做同步读盘。
    func send(_ request: URLRequest, bodyFile: URL, completion: @escaping (Result<Int, Error>) -> Void) -> (any DiagnosticsCancelable)?
}

extension DiagnosticsTransport {
    func send(_ request: URLRequest, bodyFile: URL, completion: @escaping (Result<Int, Error>) -> Void) -> (any DiagnosticsCancelable)? {
        nil
    }
}

protocol DiagnosticsCancelable: AnyObject {
    func cancel()
}

extension URLSessionTask: DiagnosticsCancelable {}

private final class DeferredUploadCancelable: DiagnosticsCancelable, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var task: (any DiagnosticsCancelable)?

    func attach(_ task: any DiagnosticsCancelable) -> Bool {
        lock.lock()
        let alreadyCancelled = cancelled
        if !alreadyCancelled { self.task = task }
        lock.unlock()
        if alreadyCancelled {
            task.cancel()
            return false
        }
        return true
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = task
        task = nil
        lock.unlock()
        active?.cancel()
    }
}

final class URLSessionDiagnosticsTransport: DiagnosticsTransport {
    private let session: URLSession
    private let readQueue = DispatchQueue(label: "matchsticks.driverstaion.diagnostics-read", qos: .utility)

    init(session: URLSession = URLSessionDiagnosticsTransport.makeSession()) {
        self.session = session
    }

    /// 短超时、无 cookie、无缓存、不等待连通——连不上就交给队列退避。
    nonisolated static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    func send(_ request: URLRequest, body: Data, completion: @escaping (Result<Int, Error>) -> Void) -> any DiagnosticsCancelable {
        let task = session.uploadTask(with: request, from: body) { _, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            completion(.success((response as? HTTPURLResponse)?.statusCode ?? 0))
        }
        task.resume()
        return task
    }

    func send(_ request: URLRequest, bodyFile: URL, completion: @escaping (Result<Int, Error>) -> Void) -> (any DiagnosticsCancelable)? {
        let handle = DeferredUploadCancelable()
        readQueue.async { [session] in
            guard !handle.isCancelled else { return }
            guard let body = try? Data(contentsOf: bodyFile) else {
                if !handle.isCancelled {
                    completion(.failure(DiagnosticsTransportError.missingBodyFile))
                }
                return
            }
            guard !handle.isCancelled else { return }
            let task = session.uploadTask(with: request, from: body) { _, response, error in
                if let error {
                    completion(.failure(error))
                    return
                }
                completion(.success((response as? HTTPURLResponse)?.statusCode ?? 0))
            }
            if handle.attach(task) {
                task.resume()
            }
        }
        return handle
    }
}

private final class PathMonitorHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: NWPathMonitor?

    func install(_ monitor: NWPathMonitor) {
        lock.lock()
        let previous = self.monitor
        self.monitor = monitor
        lock.unlock()
        previous?.pathUpdateHandler = nil
        previous?.cancel()
    }

    func cancel() {
        lock.lock()
        let active = monitor
        monitor = nil
        lock.unlock()
        active?.pathUpdateHandler = nil
        active?.cancel()
    }

    var isActiveForTest: Bool {
        lock.lock(); defer { lock.unlock() }
        return monitor != nil
    }
}

/// 网络路径快照：只保留退避唤醒判定需要的要素（是否可用 + 可用接口集合），可跨队列值传递。
struct DiagnosticsPathSnapshot: Equatable, Sendable {
    struct Interface: Equatable, Hashable, Sendable {
        var name: String
        var type: NWInterface.InterfaceType
    }

    var isSatisfied: Bool
    var interfaces: Set<Interface>

    init(isSatisfied: Bool, interfaces: Set<Interface>) {
        self.isSatisfied = isSatisfied
        self.interfaces = interfaces
    }

    init(path: NWPath) {
        isSatisfied = path.status == .satisfied
        interfaces = Set(path.availableInterfaces.map { Interface(name: $0.name, type: $0.type) })
    }
}

enum DiagnosticsUploaderEvent: Equatable {
    case enqueued(fileName: String)
    case uploaded(fileName: String)
    case retryScheduled(fileName: String, attempts: Int, error: String)
    case rejected(fileName: String, status: Int)
    case prepareFailed(fileName: String)
    case dropped(count: Int)
    case sharingDisabled(removed: Int)
}

/// 把一份已收尾的记录文件变成待发的请求体：读文件 → 取首末行拼清单 → gzip → 封帧 → 写进 Outbox。
enum DiagnosticsPreparer {
    struct Prepared {
        var id: String
        var fileName: String
        var fileURL: URL
    }

    static func gzip(_ data: Data) -> Data? {
        guard let deflate = try? (data as NSData).compressed(using: .zlib) as Data else { return nil }
        return DiagnosticsUpload.gzipContainer(deflate: deflate,
                                               crc32: DiagnosticsUpload.crc32(data),
                                               originalSize: UInt32(truncatingIfNeeded: data.count))
    }

    static func prepare(sessionFile: URL, outboxDirectory: URL) -> Prepared? {
        guard let (id, manifest) = DiagnosticsUpload.manifest(forSessionFile: sessionFile),
              let session = try? Data(contentsOf: sessionFile),
              let gzip = gzip(session) else { return nil }
        let fileName = "\(id).\(DiagnosticsUpload.outboxFileExtension)"
        let fileURL = outboxDirectory.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: outboxDirectory, withIntermediateDirectories: true)
            try DiagnosticsUpload.frame(manifest: manifest, gzip: gzip).write(to: fileURL, options: .atomic)
        } catch {
            return nil
        }
        return Prepared(id: id, fileName: fileName, fileURL: fileURL)
    }
}

@MainActor
@Observable
final class DiagnosticsUploader {

    /// 上传地址，按尝试顺序排列；空 = 这个构建没配置（或被环境变量关掉），开关不可用。
    /// 每次失败后的下一次尝试换下一个地址（轮换）：第一个地址照顾没代理的国内队伍，
    /// 后面的照顾另一种网络环境——哪个先成功算哪个。
    let endpoints: [URL]
    private(set) var sharingEnabled = false
    /// 设置页的状态行读这两个
    private(set) var pendingCount = 0
    private(set) var uploadedCount = 0

    /// 未使能才允许上传；由 DSModel 提供
    var mayUpload: () -> Bool = { true }
    var clock: () -> Date = Date.init
    var onEvent: ((DiagnosticsUploaderEvent) -> Void)?

    @ObservationIgnored private let transport: any DiagnosticsTransport
    @ObservationIgnored private let outboxDirectory: URL
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored private var state = DiagnosticsQueueState()
    @ObservationIgnored private var inFlight: (id: String, task: any DiagnosticsCancelable)?
    @ObservationIgnored private var retryTimer: Timer?
    @ObservationIgnored private let pathMonitorHolder = PathMonitorHolder()
    @ObservationIgnored private let monitorsSystemPath: Bool
    @ObservationIgnored private var lastPathSnapshot: DiagnosticsPathSnapshot?
    @ObservationIgnored private var started = false
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "matchsticks.driverstaion.diagnostics-io", qos: .utility)

    /// monitorsSystemPath：生产默认 true 监听真实系统路径；单测可传 false 关闭系统 NWPathMonitor 后注入受控路径回报。
    init(endpoints: [URL], outboxDirectory: URL, transport: any DiagnosticsTransport, monitorsSystemPath: Bool = true) {
        self.endpoints = endpoints
        self.outboxDirectory = outboxDirectory
        self.transport = transport
        self.monitorsSystemPath = monitorsSystemPath
        stateURL = outboxDirectory.appendingPathComponent("queue.json")
    }

    deinit {
        pathMonitorHolder.cancel()
    }

    var isPathMonitorActiveForTest: Bool { pathMonitorHolder.isActiveForTest }

    func flushIOForTest() {
        ioQueue.sync {}
    }

    // MARK: 生命周期

    /// 幂等：读回上次的队列、丢掉过期的、开始监听网络路径。
    func start() {
        guard !started else { return }
        started = true
        ioQueue.sync {}
        if let restored = DiagnosticsQueue.load(from: stateURL) {
            state = restored
            let expired = DiagnosticsQueue.purgeExpired(&state, now: clock())
            for item in expired { removeFile(item) }
        }
        refreshCounts()
        persist()
        if monitorsSystemPath {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let snapshot = DiagnosticsPathSnapshot(path: path)
                DispatchQueue.main.async { [weak self] in self?.handlePathSnapshot(snapshot) }
            }
            pathMonitorHolder.install(monitor)
            monitor.start(queue: DispatchQueue(label: "matchsticks.driverstaion.diagnostics-path", qos: .utility))
        }
    }

    /// 退出收尾：停在途请求、取消 NWPathMonitor 与定时器，并排空落盘队列。
    func stop() {
        pause()
        pathMonitorHolder.cancel()
        ioQueue.sync {}
    }

    func setSharing(_ enabled: Bool) {
        if enabled, endpoints.isEmpty { return }
        sharingEnabled = enabled
        // 不论开关是开是关，都先读回上次的队列再动作：清空必须在读回之后，
        // 否则调用顺序一变，落盘的待发记录会在没看一眼的情况下被覆盖掉
        start()
        if enabled {
            pump()
            return
        }
        pause()
        let removed = DiagnosticsQueue.removeAll(&state)
        for item in removed { removeFile(item) }
        persist()
        refreshCounts()
        if !removed.isEmpty { onEvent?(.sharingDisabled(removed: removed.count)) }
    }

    /// 使能了：取消在途请求，不开新的。
    func pause() {
        inFlight?.task.cancel()
        inFlight = nil
        retryTimer?.invalidate()
        retryTimer = nil
    }

    /// 失能了：继续。
    func resume() {
        pump()
    }

    /// 一份记录收尾后调用。共享没开或地址没配时什么都不做（记录本身仍留在本地）。
    func enqueue(sessionFile: URL) {
        guard sharingEnabled, !endpoints.isEmpty else { return }
        let outboxDirectory = outboxDirectory
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let prepared = DiagnosticsPreparer.prepare(sessionFile: sessionFile, outboxDirectory: outboxDirectory)
            Task { @MainActor in
                guard let self else { return }
                // 压缩期间用户可能已经关掉了共享：刚写出的文件直接删掉
                guard let prepared, self.sharingEnabled else {
                    if let prepared { try? FileManager.default.removeItem(at: prepared.fileURL) }
                    if prepared == nil { self.onEvent?(.prepareFailed(fileName: sessionFile.lastPathComponent)) }
                    return
                }
                self.add(prepared)
            }
        }
    }

    /// 推一轮：门开着、没有在途、有到期的，就发一份。发完或没得发时安排下一次。
    func pump() {
        retryTimer?.invalidate()
        retryTimer = nil
        guard sharingEnabled, !endpoints.isEmpty else { return }
        guard inFlight == nil else { return }
        guard mayUpload() else { return }
        while let item = DiagnosticsQueue.nextDue(in: state, now: clock()) {
            let fileURL = outboxDirectory.appendingPathComponent(item.fileName)
            // 这份记录已经失败过 item.attempts 次：第 n 次尝试用第 n 个地址，到头再绕回
            var request = URLRequest(url: endpoints[item.attempts % endpoints.count])
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            if let task = transport.send(request, bodyFile: fileURL, completion: { [weak self] result in
                Task { @MainActor in self?.finish(item, result) }
            }) {
                inFlight = (item.id, task)
                return
            }
            guard let body = try? Data(contentsOf: fileURL) else {
                // 请求体文件没了（被清理、磁盘出过问题）：这份发不出去，出队
                state.items.removeAll { $0.id == item.id }
                persist()
                refreshCounts()
                continue
            }
            inFlight = (item.id, transport.send(request, body: body) { [weak self] result in
                Task { @MainActor in self?.finish(item, result) }
            })
            return
        }
        refreshCounts()
        scheduleRetry()
    }

    // MARK: 内部

    private func add(_ prepared: DiagnosticsPreparer.Prepared) {
        let dropped = DiagnosticsQueue.add(
            .init(id: prepared.id, fileName: prepared.fileName, createdAt: clock()),
            to: &state, now: clock(),
        )
        for item in dropped { removeFile(item) }
        if !dropped.isEmpty { onEvent?(.dropped(count: dropped.count)) }
        persist()
        refreshCounts()
        onEvent?(.enqueued(fileName: prepared.fileName))
        pump()
    }

    private func finish(_ item: DiagnosticsQueueState.Item, _ result: Result<Int, Error>) {
        // 已被 pause() 取消的请求回来时 inFlight 是空的：忽略
        guard inFlight?.id == item.id else { return }
        inFlight = nil
        switch result {
        case .success(let status) where (200..<300).contains(status):
            DiagnosticsQueue.recordSuccess(id: item.id, in: &state)
            removeFile(item)
            onEvent?(.uploaded(fileName: item.fileName))
        case .success(let status) where status == 429 || status >= 500:
            DiagnosticsQueue.recordFailure(id: item.id, error: "HTTP \(status)", retry: true, in: &state, now: clock())
            onEvent?(.retryScheduled(fileName: item.fileName, attempts: attempts(of: item.id), error: "HTTP \(status)"))
        case .success(let status):
            // 服务端明确拒绝：重试也不会被收，出队并删文件
            DiagnosticsQueue.recordFailure(id: item.id, error: "HTTP \(status)", retry: false, in: &state, now: clock())
            removeFile(item)
            onEvent?(.rejected(fileName: item.fileName, status: status))
        case .failure(let error) where (error as? DiagnosticsTransportError) == .missingBodyFile:
            state.items.removeAll { $0.id == item.id }
            persist()
            refreshCounts()
            pump()
            return
        case .failure(let error):
            DiagnosticsQueue.recordFailure(id: item.id, error: error.localizedDescription, retry: true, in: &state, now: clock())
            onEvent?(.retryScheduled(fileName: item.fileName, attempts: attempts(of: item.id), error: error.localizedDescription))
        }
        persist()
        refreshCounts()
        pump()
    }

    private func attempts(of id: String) -> Int {
        state.items.first { $0.id == id }?.attempts ?? 0
    }

    /// 测试入口：当作网络路径刚刚变化过（显式触发，直接唤醒退避，不经路径快照过滤）。
    func simulateNetworkChangeForTest() {
        wakeForNetworkChange()
    }

    /// 测试入口：注入一次受控的系统路径回报（与 NWPathMonitor 回调同一入口）。
    func simulatePathUpdateForTest(_ snapshot: DiagnosticsPathSnapshot) {
        handlePathSnapshot(snapshot)
    }

    /// 首次初始回报只记基线；网络不可用不唤醒；只有上次非 .satisfied 恢复为 .satisfied，
    /// 或 .satisfied 下可用接口集合发生实质变化时才清退避补发。重复重估绝不清退避。
    private func handlePathSnapshot(_ snapshot: DiagnosticsPathSnapshot) {
        let previous = lastPathSnapshot
        lastPathSnapshot = snapshot
        guard let previous, snapshot.isSatisfied else { return }
        let recovered = !previous.isSatisfied
        let interfacesChanged = previous.interfaces != snapshot.interfaces
        guard recovered || interfacesChanged else { return }
        wakeForNetworkChange()
    }

    private func wakeForNetworkChange() {
        guard sharingEnabled, !state.items.isEmpty else { return }
        DiagnosticsQueue.wake(&state)
        persist()
        pump()
    }

    private func scheduleRetry() {
        guard let wake = DiagnosticsQueue.nextWake(in: state, now: clock()) else { return }
        let delay = max(1, wake.timeIntervalSince(clock()))
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.pump() }
        }
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }

    private func removeFile(_ item: DiagnosticsQueueState.Item) {
        let fileURL = outboxDirectory.appendingPathComponent(item.fileName)
        ioQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func refreshCounts() {
        pendingCount = state.items.count
        uploadedCount = state.uploadedCount
    }

    private func persist() {
        let snapshot = state
        let directory = outboxDirectory
        let destination = stateURL
        ioQueue.async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = DiagnosticsQueue.save(snapshot, to: destination)
        }
    }
}
