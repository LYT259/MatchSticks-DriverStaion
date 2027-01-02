import Foundation

// MARK: - 内置 WebUI（localhost:6768，报告 §6 架构图 / §7 功能矩阵）
//
// 纯本地 HTTP/1.1 服务：日志文件列表与下载、设置查看/覆盖、状态页（P5 打包 E2E 用）。
// 手写 BSD 套接字（经 SocketCompat 薄层，与 NT4Server 同一路线——NWListener 在 macOS 27 beta EINVAL，见 CLAUDE.md）。
// 安全边界：仅绑定 127.0.0.1（不暴露局域网）；一连接一请求（Connection: close）；
// 外部输入不可信（通用 §7）：请求行/头部容错、超长拒绝、文件名白名单 + 目录逃逸双查。
// 请求准入（2026-12-06）：Host 只认本机地址（防 DNS Rebinding）；跨站 Origin / Sec-Fetch-Site 拒绝；
// 写操作必须是 application/json（网页发得出的跨站简单请求只有 text/plain、表单、multipart）。
// 日志下载解析符号链接后再比目录边界（standardizedFileURL 只做词法规范化，挡不住符号链接）。

public final class WebUIServer {

    public struct LogFileInfo: Sendable, Equatable {
        public var name: String
        public var sizeBytes: UInt64
        public var modified: Date
    }

    /// 宿主注入的数据源（DSModel 装配；测试注入临时目录与内存字典）
    public struct Environment {
        public var logsDirectory: () -> URL?
        public var listSettings: () -> [String: String]
        /// 返回 nil = 应用成功；非 nil = 拒绝原因（键不在白名单或值非法）
        public var applySetting: (String, String) -> String?
        public var status: () -> [String: String]
        public init(logsDirectory: @escaping () -> URL?,
                    listSettings: @escaping () -> [String: String],
                    applySetting: @escaping (String, String) -> String?,
                    status: @escaping () -> [String: String]) {
            self.logsDirectory = logsDirectory
            self.listSettings = listSettings
            self.applySetting = applySetting
            self.status = status
        }
    }

    public struct Response: Equatable {
        public var status: Int
        public var reason: String
        public var contentType: String
        public var body: Data
        public static func json(_ obj: String, status: Int = 200) -> Response {
            Response(status: status, reason: status == 200 ? "OK" : "Error",
                     contentType: "application/json; charset=utf-8", body: Data(obj.utf8))
        }
    }

    public let port: UInt16
    private let env: Environment
    private let lock = NSLock()
    private var listener: CloseOnce?
    private var startingListener: CloseOnce?
    private var lifecycleGeneration = 0
    private var runningFlag = false
    private var boundPortValue: UInt16 = 0
    public var onLog: ((String) -> Void)?
    private static let acceptPollIntervalMs = 50

    public init(port: UInt16 = 6768, environment: Environment) {
        self.port = port
        self.env = environment
    }

    /// 实际绑定端口（port=0 时由内核分配；测试用）
    public var boundPort: UInt16 {
        lock.lock(); defer { lock.unlock() }
        return boundPortValue
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return runningFlag
    }

    public func start() {
        lock.lock()
        guard !runningFlag else { lock.unlock(); return }
        listener = nil
        startingListener = nil
        boundPortValue = 0
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        runningFlag = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.listenLoop(generation: generation)
        }
    }

    public func stop() {
        lock.lock()
        runningFlag = false
        boundPortValue = 0
        let starting = startingListener
        let active = listener
        startingListener = nil
        listener = nil
        lock.unlock()
        starting?.shutdownAndClose()
        active?.shutdownAndClose()
    }

    // MARK: 监听（仅回环）

    private func markListenerFailed(generation: Int, owned: CloseOnce?) {
        lock.lock()
        let matchesOwner = owned.map { listener === $0 || startingListener === $0 }
            ?? (listener == nil && startingListener == nil)
        if runningFlag && generation == lifecycleGeneration && matchesOwner {
            runningFlag = false
            boundPortValue = 0
            if listener === owned { listener = nil }
            if startingListener === owned { startingListener = nil }
        }
        lock.unlock()
    }

    private func listenLoop(generation: Int) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else {
            markListenerFailed(generation: generation, owned: nil)
            onLog?(tr("WebUI socket 创建失败"))
            return
        }
        let handle = CloseOnce(fd)
        lock.lock()
        let registered = runningFlag && generation == lifecycleGeneration && listener == nil && startingListener == nil
        if registered { startingListener = handle }
        lock.unlock()
        guard registered else { handle.close(); return }

        guard handle.withSocket({ SocketCompat.setReuseAddress($0) }) != nil else {
            handle.close()
            markListenerFailed(generation: generation, owned: handle)
            return
        }

        // 仅 127.0.0.1，绝不暴露局域网（网络序地址由 SocketCompat 构造，见其注释里的字节序陷阱）
        var addr = SocketCompat.loopbackAddress(port: port)
        let bound = handle.withSocket { SocketCompat.bindSocket($0, &addr) }
        guard bound == 0, handle.withSocket({ SocketCompat.listenSocket($0, backlog: 8) }) == 0 else {
            let err = SocketCompat.lastError
            handle.close()
            markListenerFailed(generation: generation, owned: handle)
            onLog?(tr("WebUI 监听失败 :%d（errno %d）", port, Int(err)))
            return
        }
        var realPort: UInt16 = port
        if let local = handle.withSocket({ SocketCompat.localAddress($0) }) ?? nil {
            realPort = SocketCompat.port(of: local)
        }
        guard handle.withSocket({ SocketCompat.setNonBlocking($0) }) == true else {
            handle.close()
            markListenerFailed(generation: generation, owned: handle)
            return
        }
        lock.lock()
        if runningFlag && generation == lifecycleGeneration && startingListener === handle {
            listener = handle
            startingListener = nil
            boundPortValue = realPort
            lock.unlock()
        } else {
            lock.unlock()
            handle.close()
            return
        }
        onLog?(tr("WebUI 服务已启动：http://127.0.0.1:%d（仅本机）", realPort))

        while true {
            lock.lock()
            let active = runningFlag && generation == lifecycleGeneration && listener === handle
            lock.unlock()
            if !active { handle.close(); return }
            guard handle.withSocket({ SocketCompat.waitReadable($0, timeoutMs: Self.acceptPollIntervalMs) }) == true else {
                continue
            }
            guard let client = handle.withSocket({ SocketCompat.acceptSocket($0) }) else {
                handle.close()
                return
            }
            guard client >= 0 else {
                if SocketCompat.wouldBlock(SocketCompat.lastError) { continue }
                break
            }
            _ = SocketCompat.setBlocking(client)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handle(client)
            }
        }
        handle.close()
    }

    private func handle(_ fd: Int32) {
        defer { SocketCompat.closeSocket(fd) }
        // 每连接 5 秒读超时：半开连接不悬挂线程
        _ = SocketCompat.setReceiveTimeout(fd, seconds: 5)

        guard let request = Self.readRequest(fd) else {
            let _ = Self.send(fd, Self.http(Response(status: 400, reason: "Bad Request",
                contentType: "text/plain; charset=utf-8", body: Data("bad request".utf8))))
            return
        }
        let response = Self.route(method: request.method, target: request.target,
                                  headers: request.headers, body: request.body, env: env)
        if response.status == 403 || response.status == 415 {
            noteRefusal(tr("WebUI 已拒绝请求：%@ %@（HTTP %d）", request.method, request.target, response.status))
        }
        _ = Self.send(fd, Self.http(response))
    }

    /// 准入拒绝留痕（操作员看得到「网页那边发了请求但没生效」的原因）；同类事件 10 秒内只记一条，
    /// 被刷请求时不淹没事件日志。
    private func noteRefusal(_ line: String) {
        refusalLogLock.lock()
        let quiet = Date().timeIntervalSince(lastRefusalLogAt) < 10
        if !quiet { lastRefusalLogAt = Date() }
        refusalLogLock.unlock()
        guard !quiet else { return }
        onLog?(line)
    }

    private let refusalLogLock = NSLock()
    private var lastRefusalLogAt = Date.distantPast

    // MARK: 请求读取与解析（容错：坏输入给明确错误，不崩溃——通用 §7）

    static let maxHeaderBytes = 64 * 1024
    static let maxBodyBytes = 16 * 1024

    /// 解析后的请求：头部名字已转小写（同名重复保留第一个）。
    public struct HTTPRequest: Equatable, Sendable {
        public var method: String
        public var target: String
        public var headers: [String: String]
        public var body: Data

        public func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    static func readRequest(_ fd: Int32) -> HTTPRequest? {
        var buf = [UInt8]()
        var leftover = Data() // 头终结符之后同包到达的 body 字节（POST 常见，不得丢弃）
        var scratch = [UInt8](repeating: 0, count: 8192)
        headerLoop: while buf.count < maxHeaderBytes {
            let n = SocketCompat.receive(fd, &scratch, scratch.count)
            guard n > 0 else { return nil }
            buf.append(contentsOf: scratch[0..<n])
            // 找 \r\n\r\n
            if buf.count >= 4 {
                for i in stride(from: 3, to: buf.count, by: 1) where buf[i-3] == 13 && buf[i-2] == 10 && buf[i-1] == 13 && buf[i] == 10 {
                    leftover = Data(buf[(i + 1)...])
                    buf.removeSubrange((i + 1)...)
                    break headerLoop
                }
            }
        }
        // 头部读满上限仍没有终结符：旧实现会把这截头部当完整请求继续处理，这里直接拒绝
        guard buf.count < maxHeaderBytes, let head = String(bytes: buf, encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let parts = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1") else { return nil }
        let method = String(parts[0]).uppercased()

        var headers: [String: String] = [:]
        var contentLength = 0
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Host / Content-Length 重复出现即请求走私歧义：拒绝，不挑其中一个
            if headers[name] != nil, name == "host" || name == "content-length" { return nil }
            if headers[name] == nil { headers[name] = value }
            switch name {
            case "content-length":
                guard let length = Int(value), length >= 0 else { return nil }
                contentLength = length
            case "transfer-encoding":
                return nil // 拒绝 chunked（本地 UI 不会用）
            default: break
            }
        }
        guard contentLength <= maxBodyBytes else { return nil }
        var body = leftover.count > contentLength ? Data(leftover.prefix(contentLength)) : leftover
        while body.count < contentLength {
            let n = SocketCompat.receive(fd, &scratch, min(scratch.count, contentLength - body.count))
            guard n > 0 else { return nil }
            body.append(contentsOf: scratch[0..<n])
        }
        return HTTPRequest(method: method, target: String(parts[1]), headers: headers, body: body)
    }

    /// 全部发完才返回 true（半包续写；失败即 false）
    public static func send(_ fd: Int32, _ data: Data) -> Bool {
        SocketCompat.sendAll(fd, data)
    }

    static func http(_ r: Response) -> Data {
        let head = "HTTP/1.1 \(r.status) \(r.reason)\r\n"
            + "Content-Type: \(r.contentType)\r\n"
            + "Content-Length: \(r.body.count)\r\n"
            + "Connection: close\r\n\r\n"
        return Data(head.utf8) + r.body
    }

    // MARK: 路由（纯函数，行为测试直接驱动）

    /// 唯一路由入口：先过准入检查（admission），再分发。
    public static func route(method: String, target: String, headers: [String: String], body: Data,
                             env: Environment) -> Response {
        if let refusal = admission(method: method, headers: headers) { return refusal }
        return routeAdmitted(method: method, target: target, body: body, env: env)
    }

    /// 请求准入（纯函数，可测）。返回 nil = 放行。
    /// - Host 必须是本机地址（127.0.0.1 / localhost，可带端口）：DNS Rebinding 下浏览器会把攻击者的
    ///   域名放进 Host，只认本机地址就把它挡在外面；
    /// - Sec-Fetch-Site 存在时必须是 same-origin / none；
    /// - Origin 存在时必须与本服务同源（http:// + 请求自己的 Host）；
    /// - 写操作（非 GET / HEAD）的 Content-Type 必须是 application/json。
    public static func admission(method: String, headers: [String: String]) -> Response? {
        // 头部名字不分大小写：套接字路径给的是已转小写的键，直接调用路由的调用方可以写 "Host"
        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        guard let rawHost = header("Host") else {
            return .json("{\"error\":\"host not allowed\"}", status: 403)
        }
        let host = rawHost.trimmingCharacters(in: .whitespaces)
        guard isLoopbackHostHeader(host) else {
            return .json("{\"error\":\"host not allowed\"}", status: 403)
        }
        if let site = header("Sec-Fetch-Site")?.lowercased(), site != "same-origin", site != "none" {
            return .json("{\"error\":\"cross-site request refused\"}", status: 403)
        }
        if let origin = header("Origin"), origin.lowercased() != "http://\(host.lowercased())" {
            return .json("{\"error\":\"cross-origin request refused\"}", status: 403)
        }
        let verb = method.uppercased()
        if verb != "GET", verb != "HEAD", !isJSONContentType(header("Content-Type")) {
            return .json("{\"error\":\"content-type must be application/json\"}", status: 415)
        }
        return nil
    }

    /// Host 头是否为本机地址：`127.0.0.1` 或 `localhost`，后面可跟一个 `:端口`（1–5 位数字）。
    /// 子域伪装（`127.0.0.1.evil.example`、`localhost.evil.example`）与其它任何名字都不算。
    public static func isLoopbackHostHeader(_ header: String) -> Bool {
        let host = header.trimmingCharacters(in: .whitespaces).lowercased()
        let parts = host.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count <= 2, parts[0] == "127.0.0.1" || parts[0] == "localhost" else { return false }
        if parts.count == 2 {
            let port = parts[1]
            guard !port.isEmpty, port.count <= 5, port.utf8.allSatisfy({ (48...57).contains($0) }) else { return false }
        }
        return true
    }

    /// 媒体类型（分号前，去空白、不分大小写）是否为 application/json；参数与大小写不影响判定。
    public static func isJSONContentType(_ value: String?) -> Bool {
        guard let value else { return false }
        let mediaType = value.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        return mediaType == "application/json"
    }

    private static func routeAdmitted(method: String, target: String, body: Data, env: Environment) -> Response {
        // 拆 path 与 query
        var path = target
        var query: [String: String] = [:]
        if let q = target.firstIndex(of: "?") {
            path = String(target[target.startIndex..<q])
            let qs = target[target.index(after: q)...]
            for pair in qs.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard let k = percentDecode(String(kv[0])) else { return .json("{\"error\":\"bad query\"}", status: 400) }
                let v = kv.count > 1 ? (percentDecode(String(kv[1])) ?? "") : ""
                query[k] = v
            }
        }
        guard let decodedPath = percentDecode(path), decodedPath.count <= 256 else {
            return .json("{\"error\":\"bad path\"}", status: 400)
        }

        switch (method, decodedPath) {
        case ("GET", "/"), ("GET", "/index.html"):
            // 页面语言：?lang=zh|en 覆盖，否则跟随 App 当前生效语言（系统/手动）
            let language = queryLanguageOverride(query) ?? LanguageManager.shared.currentEffective
            return Response(status: 200, reason: "OK", contentType: "text/html; charset=utf-8",
                            body: Data(indexHTML(language: language).utf8))
        case ("GET", "/api/status"):
            return .json(jsonObject(env.status()))
        case ("GET", "/api/logs"):
            guard let dir = env.logsDirectory() else {
                return .json("{\"error\":\"logs unavailable\"}", status: 503)
            }
            let files = listLogFiles(in: dir)
            let items = files.map {
                "{\"name\":\(jsonString($0.name)),\"size\":\($0.sizeBytes),\"modified\":\(Int($0.modified.timeIntervalSince1970))}"
            }.joined(separator: ",")
            return .json("{\"logs\":[\(items)]}")
        case ("GET", "/api/settings"):
            return .json("{\"settings\":\(jsonObject(env.listSettings()))}")
        case ("POST", "/api/settings"):
            return applySettings(body: body, env: env)
        case ("GET", "/logs"), ("GET", "/api/logs/download"):
            return .json("{\"error\":\"missing file name (?file=)\"}", status: 400)
        default:
            // /logs/<name> 下载
            if method == "GET", decodedPath.hasPrefix("/logs/") {
                let name = String(decodedPath.dropFirst("/logs/".count))
                return downloadLog(name: name, env: env)
            }
            return .json("{\"error\":\"not found\"}", status: 404)
        }
    }

    static func applySettings(body: Data, env: Environment) -> Response {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: String],
              !obj.isEmpty else {
            return .json("{\"error\":\"body must be a non-empty flat JSON object of strings\"}", status: 400)
        }
        var applied: [String] = []
        var rejected: [String] = []
        for (key, value) in obj.sorted(by: { $0.key < $1.key }) {
            if let reason = env.applySetting(key, value) {
                rejected.append("\(jsonString(key)):\(jsonString(reason))")
            } else {
                applied.append(jsonString(key))
            }
        }
        let appliedJSON = "[" + applied.joined(separator: ",") + "]"
        let rejectedJSON = "{" + rejected.joined(separator: ",") + "}"
        return .json("{\"applied\":\(appliedJSON),\"rejected\":\(rejectedJSON)}")
    }

    // MARK: 文件服务（白名单 + 目录逃逸双查）

    static let allowedFileChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.- ()")

    static func isValidLogFileName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 128,
              !name.hasPrefix("."), !name.contains(".."),
              name.range(of: "[^a-zA-Z0-9_.\\-() ]", options: .regularExpression) == nil else { return false }
        return ["dslog", "wpilog", "dsrec"].contains((name as NSString).pathExtension.lowercased())
    }

    static func listLogFiles(in dir: URL) -> [LogFileInfo] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var files: [LogFileInfo] = []
        for name in names where isValidLogFileName(name) {
            let url = dir.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? UInt64,
                  let mtime = attrs[.modificationDate] as? Date else { continue }
            files.append(LogFileInfo(name: name, sizeBytes: size, modified: mtime))
        }
        return files.sorted { $0.modified > $1.modified }
    }

    static func downloadLog(name: String, env: Environment) -> Response {
        guard let raw = name.removingURLFragmentSafety(), isValidLogFileName(raw),
              let dir = env.logsDirectory() else {
            return .json("{\"error\":\"invalid file name\"}", status: 404)
        }
        // 解符号链接后再比目录边界：日志目录里一个指向外部的符号链接（名字与扩展名都合法）
        // 就能把任意文件交出去，standardizedFileURL 只做词法规范化看不到它。
        // 目录与文件都解析，临时目录本身经 /var → /private/var 一类链接时两边才对得上。
        let directory = dir.resolvingSymlinksInPath().standardizedFileURL.path
        let url = dir.appendingPathComponent(raw).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(directory + "/"),
              let data = FileManager.default.contents(atPath: url.path) else {
            return .json("{\"error\":\"file not found\"}", status: 404)
        }
        return Response(status: 200, reason: "OK",
                        contentType: "application/octet-stream", body: data)
    }

    // MARK: JSON 与 URL 工具

    static func jsonString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    static func jsonObject(_ dict: [String: String]) -> String {
        "{" + dict.sorted { $0.key < $1.key }.map { "\(jsonString($0.key)):\(jsonString($0.value))" }.joined(separator: ",") + "}"
    }

    static func percentDecode(_ s: String) -> String? {
        let out = s.replacingOccurrences(of: "+", with: " ")
        guard out.utf8.count <= 512 else { return nil }
        return out.removingPercentEncoding ?? nil
    }

    /// ?lang= 覆盖：zh/zh-hans/chinese → 中文，en/english → 英文；非法/缺省返回 nil（回落 App 当前语言）
    public static func queryLanguageOverride(_ query: [String: String]) -> AppLanguage? {
        switch query["lang"]?.lowercased() {
        case "zh", "zh-hans", "chinese": return .chinese
        case "en", "english": return .english
        default: return nil
        }
    }

    /// 首页模板（双语）：文案成对维护，结构与样式保持一致
    public static func indexHTML(language: AppLanguage) -> String {
        switch language {
        case .chinese:
            return """
            <!doctype html><html><head><meta charset="utf-8"><title>MatchSticks Driver Station</title>
            <style>body{font-family:-apple-system;font-size:14px;margin:24px;color:#1d1d1f}
            h1{font-size:20px}code{background:#f2f2f4;padding:2px 5px;border-radius:4px}
            a{color:#0066cc}</style></head><body>
            <h1>MatchSticks Driver Station · WebUI</h1>
            <p>本机调试与支持页（仅 127.0.0.1 可访问）。</p>
            <ul>
            <li><a href="/api/status">/api/status</a> — 连接/使能/急停/更新门状态</li>
            <li><a href="/api/logs">/api/logs</a> — 日志文件列表（.dslog/.wpilog/.dsrec）</li>
            <li>/logs/&lt;文件名&gt; — 下载日志文件</li>
            <li><a href="/api/settings">/api/settings</a> — 查看设置</li>
            <li><code>POST /api/settings</code> — 覆盖设置（JSON 字符串键值，逐键校验）</li>
            </ul></body></html>
            """
        case .english:
            return """
            <!doctype html><html><head><meta charset="utf-8"><title>MatchSticks Driver Station</title>
            <style>body{font-family:-apple-system;font-size:14px;margin:24px;color:#1d1d1f}
            h1{font-size:20px}code{background:#f2f2f4;padding:2px 5px;border-radius:4px}
            a{color:#0066cc}</style></head><body>
            <h1>MatchSticks Driver Station · WebUI</h1>
            <p>Local debugging and support page (127.0.0.1 only).</p>
            <ul>
            <li><a href="/api/status">/api/status</a> — connection / enable / E-Stop / update-gate status</li>
            <li><a href="/api/logs">/api/logs</a> — log file list (.dslog/.wpilog/.dsrec)</li>
            <li>/logs/&lt;file name&gt; — download a log file</li>
            <li><a href="/api/settings">/api/settings</a> — view settings</li>
            <li><code>POST /api/settings</code> — override settings (flat JSON strings, per-key validation)</li>
            </ul></body></html>
            """
        }
    }
}

// String 小扩展（仅本文件用）
extension String {
    func removingURLFragmentSafety() -> String? {
        // 去掉可能混入的 #fragment 与空字符
        guard !contains("\0") else { return nil }
        if let hash = firstIndex(of: "#") { return String(self[startIndex..<hash]) }
        return self
    }
}
