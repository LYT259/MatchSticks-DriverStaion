import Foundation

// MARK: - AI 审计日志：结构化 JSONL（AI CLI Phase 1 内核安全引擎，ADR-0022）
//
// 每条记录一行 JSON，字段固定：序号、时间、会话、动作、参数摘要、判定、错误码、拦截原因。
// 落盘路径做规范校验：目录取解析符号链接之后的规范路径，日志文件本身与轮转备份都不能是符号链接，
// 防止有人用一条链接把审计写到别处。文件有大小上限，到量轮转一份备份，磁盘占用有界。
// 序号跨轮转、跨重开连续：保留的两份文件里不重号，桌面分页才靠它当游标。
// 同一目录只有一个写入者；操作系统文件锁同时管住同进程与不同进程。未取得写所有权的实例只做加锁一致性读取。

/// 一次动作的判定结果类别。
public enum AIAuditDecision: String, Sendable, CaseIterable {
    case allowed
    case denied
    case failed
    /// 不是动作，是宿主侧的状态变化（会话开始、结束、熔断、撤权）
    case event
}

/// 一条审计记录。
public struct AIAuditRecord: Sendable, Equatable {
    public static let maximumActionBytes = 64
    public static let maximumSessionBytes = 128
    public static let maximumReasonBytes = 256
    public static let defaultMaximumParameterBytes = 4096

    public var sequence: Int64
    public var timestamp: Date
    public var sessionID: String
    public var action: String
    /// 参数摘要，已经截断
    public var parameters: AIJSON
    public var decision: AIAuditDecision
    public var errorCode: AIErrorCode?
    public var reason: String?

    public init(sequence: Int64, timestamp: Date, sessionID: String, action: String, parameters: AIJSON,
                decision: AIAuditDecision, errorCode: AIErrorCode?, reason: String?) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.sessionID = sessionID
        self.action = action
        self.parameters = parameters
        self.decision = decision
        self.errorCode = errorCode
        self.reason = reason
    }

    public var json: AIJSON {
        var object: [String: AIJSON] = [
            "seq": .int(sequence),
            "time": .double((timestamp.timeIntervalSince1970 * 1000).rounded() / 1000),
            "session": .string(sessionID),
            "action": .string(action),
            "params": parameters,
            "decision": .string(decision.rawValue),
        ]
        if let errorCode { object["errorCode"] = .string(errorCode.rawValue) }
        if let reason { object["reason"] = .string(reason) }
        return .object(object)
    }

    /// 容错读回：缺字段或类型不对就返回 nil，不崩溃。
    public static func fromJSON(_ value: AIJSON) -> AIAuditRecord? {
        guard let object = value.objectValue,
              let session = object["session"]?.stringValue,
              let action = object["action"]?.stringValue,
              let decisionRaw = object["decision"]?.stringValue,
              let decision = AIAuditDecision(rawValue: decisionRaw),
              let time = object["time"]?.doubleValue else { return nil }
        return AIAuditRecord(
            sequence: object["seq"]?.intValue ?? 0,
            timestamp: Date(timeIntervalSince1970: time),
            sessionID: session,
            action: action,
            parameters: object["params"] ?? .null,
            decision: decision,
            errorCode: object["errorCode"]?.stringValue.flatMap(AIErrorCode.init(rawValue:)),
            reason: object["reason"]?.stringValue
        )
    }

    /// 参数摘要的字节上限。超了就换成「已截断 + 原始字节数 + 开头一段」。上限管的是换完之后的整个值，
    /// 包装用的键也算在里面（#164）：包装本身先占掉几十字节，预览里的转义序列上 JSON 时还会再变长。
    static func boundedParameters(_ value: AIJSON, maximumBytes: Int) -> AIJSON {
        let encoded = AIJSON.encodeToString(value)
        guard encoded.utf8.count > maximumBytes else { return value }
        let originalBytes = Int64(encoded.utf8.count)
        func wrapped(_ preview: String) -> AIJSON {
            ["truncated": true, "originalBytes": .int(originalBytes), "preview": .string(preview)]
        }
        var budget = maximumBytes - AIJSON.encodeToString(wrapped("")).utf8.count
        var preview = budget > 0 ? AIUntrustedData.sanitizedText(encoded, maximumBytes: budget) : ""
        while budget > 0 {
            let size = AIJSON.encodeToString(wrapped(preview)).utf8.count
            if size <= maximumBytes { break }
            budget -= size - maximumBytes
            preview = budget > 0 ? AIUntrustedData.sanitizedText(encoded, maximumBytes: budget) : ""
        }
        return wrapped(preview)
    }
}

/// 路径的规范校验，三平台同一套（经 FileManager 的可移植 API，不用平台的 lstat）。
public enum AISafePath {
    /// 只看路径本身，不跟随：是符号链接（含悬空链接）返回 true。
    public static func isSymbolicLink(_ url: URL) -> Bool {
        var path = url.path
        while path.count > 1, path.hasSuffix("/") || path.hasSuffix("\\") { path.removeLast() }
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    /// 解析符号链接之后的规范路径，路径还不存在时也一样。
    ///
    /// Foundation 的 resolvingSymlinksInPath 只认整条都存在的路径：路径里有还不存在的部分时，它一个链接也不解析，原样返回。
    /// 根目录存在而子路径还不存在时，两边的写法就对不上（根目录经由符号链接写的，或者 Windows 上用户目录是 8.3 短名）：
    /// 在根内的路径被判成不在根内。链接指向根目录之外时反过来，不在根内的路径被判成在根内（#167）。
    /// 所以整条路径不存在时，先找到离它最近的、打得开的那一级祖先，把那一级解析掉，余下的部分原样接回去。
    /// 余下的部分都还不存在，不会是链接；只有紧接着的那一级可能是悬空链接，按它指向的位置接上去。
    ///
    /// 输入路径自己带 .. 时照系统打开这条路径的走法（#181）。macOS 与 Linux 先解析链接，再从链接指向的位置退一级。
    /// Windows 反过来，先按写法消掉 ..，再处理链接，开头那一步按写法抵消就是它的真实落点。
    public static func canonicalURL(_ url: URL) -> URL {
        resolvedCanonicalURL(url) ?? url.standardizedFileURL
    }

    /// 覆盖 Windows NTFS 的 64 层；同一次解析的所有分支共用这一份预算。
    private static let maximumLinksFollowed = 64

    private static func resolvedCanonicalURL(_ url: URL) -> URL? {
        var linksFollowed = 0
        return canonicalURL(url, linksFollowed: &linksFollowed)
    }

    private static func canonicalURL(_ url: URL, linksFollowed: inout Int) -> URL? {
        guard url.isFileURL, !url.path.isEmpty else { return url.standardizedFileURL }
        #if os(Windows)
        return resolvingLinks(in: url, linksFollowed: &linksFollowed)
        #else
        return foldingParentReferences(in: url, linksFollowed: &linksFollowed)
            ?? resolvingLinks(in: url, linksFollowed: &linksFollowed)
        #endif
    }

    #if !os(Windows)
    /// 输入路径自己带 ..：逐级走一遍，走到 .. 之前先把到上一级为止的部分解析掉，再退一级。路径里没有 .. 就返回 nil。
    ///
    /// 不能先按写法把 .. 抵消：抵消之后链接已经不在路径里，解析不到它指向的位置。链接指向根目录之外、.. 后面的叶子
    /// 还不存在时，根外的位置会被算回根内（#181）。叶子存在时 Foundation 会先解析链接，所以只有这一半是错的。
    /// 「到上一级为止」直接取原路径写法的前一段，它本身就是一条能打开的路径。
    private static func foldingParentReferences(in url: URL, linksFollowed: inout Int) -> URL? {
        let path = url.path
        // 遇到第一个 .. 之后，走到这里的位置放在这里，后面的每一级都接在它上面
        var location: URL?
        var index = path.startIndex
        while index < path.endIndex {
            // 分隔符归在上一级的写法里
            while index < path.endIndex, path[index] == "/" { index = path.index(after: index) }
            guard index < path.endIndex else { break }
            let start = index
            while index < path.endIndex, path[index] != "/" { index = path.index(after: index) }
            let name = path[start..<index]
            if name == "." || (name != ".." && location == nil) { continue }
            // 第一个 .. 之前，原路径的写法里没有 ..
            let base = location ?? URL(fileURLWithPath: String(path[..<start]), isDirectory: true)
            if name == ".." {
                guard let resolved = resolvingLinks(in: base, linksFollowed: &linksFollowed) else { return nil }
                location = resolved.deletingLastPathComponent()
            } else {
                location = base.appendingPathComponent(String(name))
            }
        }
        guard let location else { return nil }
        return resolvingLinks(in: location, linksFollowed: &linksFollowed)
    }
    #endif

    /// 整条路径存在就交给 Foundation；不存在就找到离它最近的、打得开的那一级祖先，把那一级解析掉，余下的部分原样接回去。
    /// macOS 与 Linux 上进来时路径里已经没有 ..；Windows 上 .. 在第一行按写法抵消，那正是系统打开路径时的走法
    /// （实测 Windows 11：root\escape\..\x 打开的是 root\x，escape 是指向别处的目录链接）。
    private static func resolvingLinks(in url: URL, linksFollowed: inout Int) -> URL? {
        let manager = FileManager.default
        let standardized = url.standardizedFileURL
        var ancestor = standardized
        var remainder: [String] = []
        // fileExists 跟着链接走，悬空链接在它眼里不存在，所以链接要另外认
        while !(manager.fileExists(atPath: ancestor.path) || isSymbolicLink(ancestor)) {
            let parent = ancestor.deletingLastPathComponent()
            // 到了文件系统的根还不存在：没有能解析的部分了
            guard parent.path != ancestor.path else { return standardized }
            remainder.insert(ancestor.lastPathComponent, at: 0)
            ancestor = parent
        }
        guard !manager.fileExists(atPath: ancestor.path) else {
            // 这一级打得开：交给 Foundation 解析（符号链接、Windows 的短名和末尾带点的写法都归它管），余下的原样接回去
            return ancestor.resolvingSymlinksInPath().standardizedFileURL.appending(remainder)
        }
        // 悬空链接读不出目标，或者整条解析已经用完共享预算，都不能按原路径放行。
        guard linksFollowed < maximumLinksFollowed, let target = try? manager.destinationOfSymbolicLink(atPath: ancestor.path) else {
            return nil
        }
        linksFollowed += 1
        let spliced: URL
        if isAbsolutePath(target) {
            spliced = URL(fileURLWithPath: target)
        } else {
            // 相对目标是相对「链接所在的真实目录」说的：父目录先解析掉再接上去。
            // 不解析就接，目标里的 .. 会和路径里的链接目录名按写法抵消，把根外的位置算回根内（#172）。
            // 读得到这条链接，它的父目录就一定打得开，resolvingSymlinksInPath 解析得了它
            let parent = ancestor.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            spliced = parent.appendingPathComponent(target)
        }
        // 目标串里的 .. 留给下一轮：macOS 与 Linux 上由逐级解析从链接指向的位置往上退（#189），
        // 先做标准化会把它按写法抵消。Windows 上下一轮进来先按写法抵消，和系统打开路径时的走法一致。
        return canonicalURL(remainder.reduce(spliced) { $0.appendingPathComponent($1) }, linksFollowed: &linksFollowed)
    }

    /// 以 / 开头（Windows 上还可以是反斜杠或盘符）的才算绝对路径，其余都是相对于链接所在目录的。规则同 AILogExport。
    private static func isAbsolutePath(_ path: String) -> Bool {
        #if os(Windows)
        guard let first = path.utf8.first else { return false }
        let second = path.utf8.dropFirst().first
        return first == UInt8(ascii: "/") || first == UInt8(ascii: "\\") || (second == UInt8(ascii: ":") && first != UInt8(ascii: ":"))
        #else
        return path.hasPrefix("/")
        #endif
    }

    public static func isRegularFile(_ url: URL) -> Bool {
        fileType(url) == .typeRegular
    }

    public static func isDirectory(_ url: URL) -> Bool {
        fileType(url) == .typeDirectory
    }

    /// attributesOfItem 不跟随链接，所以链接的类型是 typeSymbolicLink。
    private static func fileType(_ url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    /// 解析符号链接之后，url 必须严格位于 root 之内（相等不算）。Windows 上不分大小写。
    public static func contained(_ url: URL, within root: URL) -> Bool {
        guard let resolvedChild = resolvedCanonicalURL(url), let resolvedRoot = resolvedCanonicalURL(root) else { return false }
        var child = resolvedChild.path
        var parent = resolvedRoot.path
        while parent.count > 1, parent.hasSuffix("/") || parent.hasSuffix("\\") { parent.removeLast() }
        while child.count > 1, child.hasSuffix("/") || child.hasSuffix("\\") { child.removeLast() }
        #if os(Windows)
        child = child.lowercased()
        parent = parent.lowercased()
        #endif
        guard child.hasPrefix(parent), child.count > parent.count else { return false }
        let separator = child[child.index(child.startIndex, offsetBy: parent.count)]
        return separator == "/" || separator == "\\"
    }
}

private extension URL {
    /// 逐级接上余下的路径组件；没有就原样返回
    func appending(_ components: [String]) -> URL {
        components.reduce(self) { $0.appendingPathComponent($1) }.standardizedFileURL
    }
}

/// JSONL 审计日志。线程安全；写入失败不抛出，记在 lastWriteFailure 里，由控制宿主据此立即 fail-closed。
public final class AIAuditLog: @unchecked Sendable {
    public static let fileName = "ai-audit.jsonl"
    public static let rotatedFileName = "ai-audit.1.jsonl"
    static let writerLockFileName = "ai-audit.writer.lock"
    static let contentsLockFileName = "ai-audit.contents.lock"

    public struct Options: Sendable, Equatable {
        /// 单个文件的上限，到量轮转。磁盘上最多两份。
        public var maximumFileBytes: Int64 = 16 * 1024 * 1024
        public var maximumParameterBytes = AIAuditRecord.defaultMaximumParameterBytes
        public init() {}
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notDirectory(String)
        case symbolicLinkRejected(String)
        case escapesDirectory(String)
        case notRegularFile(String)
        case cannotOpen(String)
        case cannotWrite(String)

        public var description: String {
            switch self {
            case .notDirectory(let path): return "not a directory: \(path)"
            case .symbolicLinkRejected(let path): return "symbolic link rejected: \(path)"
            case .escapesDirectory(let path): return "path escapes the audit directory: \(path)"
            case .notRegularFile(let path): return "not a regular file: \(path)"
            case .cannotOpen(let path): return "cannot open: \(path)"
            case .cannotWrite(let path): return "cannot write: \(path)"
            }
        }
    }

    /// 读取与导出的过滤条件。
    public struct Query: Sendable, Equatable {
        public var limit: Int?
        public var since: Date?
        public var until: Date?
        public var newestFirst: Bool
        public var session: String?

        public init(limit: Int? = nil, since: Date? = nil, until: Date? = nil, newestFirst: Bool = true, session: String? = nil) {
            self.limit = limit
            self.since = since
            self.until = until
            self.newestFirst = newestFirst
            self.session = session
        }
    }

    /// 规范化之后的目录。
    public let directory: URL
    private var writeFailure: Failure?
    /// 最近一次写入失败的原因；读取与写入共用同一把锁。
    public var lastWriteFailure: Failure? {
        lock.lock()
        defer { lock.unlock() }
        return writeFailure
    }
    /// 当前实例持有目录写所有权、句柄可写且从未留下未处理的写盘 / 轮转失败。
    public var isWriteHealthy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !readOnly && writerLock != nil && handle != nil && writeFailure == nil
    }
    /// 未取得写所有权的实例可以读取一致快照，但所有追加都会被拒绝。
    public var isReadOnly: Bool {
        lock.lock()
        defer { lock.unlock() }
        return readOnly
    }

    private let options: Options
    private let clock: () -> Date
    private let lock = NSLock()
    private var handle: FileHandle?
    private var writerLock: AIAuditFileLock?
    private var contentsLock: AIAuditFileLock?
    private var readOnly = false
    private var currentBytes: Int64 = 0
    /// 下一条记录的序号。打开日志时从保留的两份文件恢复一次，之后只增不减；轮转换的是文件，不动它（#368）。
    private var nextSequence: Int64 = 1
    /// 序号已经用到 Int64 上限，再往下编不出不重复的号。之后每一条都拒写，宿主按审计写入失败处理。
    private var sequenceExhausted = false

    public var fileURL: URL { directory.appendingPathComponent(AIAuditLog.fileName, isDirectory: false) }
    public var rotatedFileURL: URL { directory.appendingPathComponent(AIAuditLog.rotatedFileName, isDirectory: false) }

    /// 目录必须已经存在。不存在时不自动创建：审计落在哪应该是宿主明确决定的。
    public init(directory: URL, options: Options = Options(), clock: @escaping () -> Date = Date.init) throws {
        guard AISafePath.isDirectory(directory) else { throw Failure.notDirectory(directory.path) }
        self.directory = AISafePath.canonicalURL(directory)
        self.options = options
        self.clock = clock
        let writerLockURL = self.directory.appendingPathComponent(Self.writerLockFileName, isDirectory: false)
        let contentsLockURL = self.directory.appendingPathComponent(Self.contentsLockFileName, isDirectory: false)
        let ownership = try AIAuditFileLock(url: writerLockURL, directory: self.directory)
        do {
            try ownership.acquire(.exclusive, nonBlocking: true)
        } catch AIAuditFileLock.Failure.busy {
            readOnly = true
            writeFailure = .cannotWrite("writer_already_active")
            contentsLock = try AIAuditFileLock(url: contentsLockURL, directory: self.directory)
            return
        } catch {
            throw Failure.cannotOpen(writerLockURL.path)
        }
        writerLock = ownership
        do {
            contentsLock = try AIAuditFileLock(url: contentsLockURL, directory: self.directory)
            try withContentsLock(.exclusive) {
                try openCurrentFile()
                try recoverSequence()
            }
        } catch {
            try? handle?.close()
            handle = nil
            writerLock = nil
            throw error
        }
    }

    deinit {
        try? handle?.close()
        writerLock = nil
    }

    // MARK: 写

    @discardableResult
    public func append(session: String, action: String, parameters: AIJSON = .null,
                       decision: AIAuditDecision, errorCode: AIErrorCode? = nil, reason: String? = nil) -> Bool {
        var record = AIAuditRecord(sequence: 0, timestamp: Date(timeIntervalSince1970: 0), sessionID: session,
                                   action: action, parameters: parameters, decision: decision,
                                   errorCode: errorCode, reason: reason)
        return append(&record)
    }

    /// 追加一条记录。序号与时间由日志分配；自由文本字段就地转义与截断。
    @discardableResult
    public func append(_ record: inout AIAuditRecord) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !readOnly else {
            writeFailure = .cannotWrite("writer_already_active")
            return false
        }
        guard !sequenceExhausted else { return false }
        record.sequence = nextSequence
        record.timestamp = clock()
        if nextSequence == Int64.max {
            // 最后一个号分出去了，这一条照写，之后的都写不了。立刻按写入失败报出去，宿主好断开监听。
            sequenceExhausted = true
            writeFailure = .cannotWrite("sequence_exhausted")
        } else {
            nextSequence += 1
        }
        record.sessionID = AIUntrustedData.sanitizedText(record.sessionID, maximumBytes: AIAuditRecord.maximumSessionBytes)
        record.action = AIUntrustedData.sanitizedText(record.action, maximumBytes: AIAuditRecord.maximumActionBytes)
        record.reason = record.reason.map { AIUntrustedData.sanitizedText($0, maximumBytes: AIAuditRecord.maximumReasonBytes) }
        record.parameters = AIAuditRecord.boundedParameters(record.parameters, maximumBytes: options.maximumParameterBytes)
        let line = AIJSON.encodeLine(record.json)
        do {
            return try withContentsLock(.exclusive) { writeLocked(line) }
        } catch let failure as Failure {
            writeFailure = failure
            return false
        } catch {
            writeFailure = .cannotWrite("contents_lock")
            return false
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.close()
        handle = nil
        writerLock = nil
    }

    // MARK: 读与导出

    public func read(_ query: Query = Query()) throws -> [AIAuditRecord] {
        lock.lock()
        defer { lock.unlock() }
        return try withContentsLock(.shared) {
            AIAuditLog.apply(query, to: try readRetainedLocked())
        }
    }

    /// 按时间顺序（旧 → 新）导出为 JSONL。
    public func exportJSONL(_ query: Query = Query()) throws -> Data {
        var oldestFirst = query
        oldestFirst.newestFirst = false
        var data = Data()
        for record in try read(oldestFirst) { data.append(AIJSON.encodeLine(record.json)) }
        return data
    }

    /// 导出到文件。目标已存在、是符号链接（含指向不存在目标的悬空链接）或不是落在已存在的目录里，都拒绝。
    public func export(_ query: Query = Query(), to destination: URL) throws {
        let data = try exportJSONL(query)
        // 先按路径本身查链接，再查存在不存在：悬空链接在 FileManager 眼里「不存在」，直接建文件会跟到链接的目标
        guard !AISafePath.isSymbolicLink(destination) else { throw Failure.symbolicLinkRejected(destination.path) }
        if FileManager.default.fileExists(atPath: destination.path) {
            throw Failure.cannotWrite("destination_exists: \(destination.path)")
        }
        let parent = destination.deletingLastPathComponent()
        guard AISafePath.isDirectory(parent) else { throw Failure.notDirectory(parent.path) }
        // 链接是在上面那次检查之后才出现的：不写穿
        if FileManager.default.createFile(atPath: destination.path, contents: data,
                                          attributes: [.posixPermissions: 0o600]) { return }
        if AISafePath.isSymbolicLink(destination) { throw Failure.symbolicLinkRejected(destination.path) }
        throw Failure.cannotWrite(destination.path)
    }

    // MARK: 内部

    private func withContentsLock<T>(_ mode: AIAuditFileLock.Mode, _ body: () throws -> T) throws -> T {
        guard let contentsLock else { throw Failure.cannotOpen("contents_lock") }
        do {
            try contentsLock.acquire(mode)
        } catch {
            throw Failure.cannotOpen("contents_lock")
        }
        let result: T
        do {
            result = try body()
        } catch {
            try? contentsLock.unlock()
            throw error
        }
        do {
            try contentsLock.unlock()
        } catch {
            throw mode == .exclusive ? Failure.cannotWrite("contents_unlock") : Failure.cannotOpen("contents_unlock")
        }
        return result
    }

    private func validateExistingFile(_ url: URL) throws {
        guard !AISafePath.isSymbolicLink(url) else { throw Failure.symbolicLinkRejected(url.path) }
        guard AISafePath.isRegularFile(url) else { throw Failure.notRegularFile(url.path) }
        guard AISafePath.contained(url, within: directory) else { throw Failure.escapesDirectory(url.path) }
    }

    /// 保留的两份文件里的全部记录，按写入先后：先备份、后当前文件，各自按行序。不过滤、不排序。
    /// 桌面分页拿它给同号的记录定先后；通用 read 按墙钟排，校时回拨之后就不是写入顺序了。
    func readInAppendOrder() throws -> [AIAuditRecord] {
        lock.lock()
        defer { lock.unlock() }
        return try withContentsLock(.shared) { try readRetainedLocked() }
    }

    private func readRetainedLocked() throws -> [AIAuditRecord] {
        var records: [AIAuditRecord] = []
        for url in [rotatedFileURL, fileURL] {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            try validateExistingFile(url)
            records += AIAuditLog.parse(try Data(contentsOf: url))
        }
        return records
    }

    private func openCurrentFile() throws {
        let manager = FileManager.default
        let url = fileURL
        // 先按路径本身查链接，再查存在不存在：悬空链接在 FileManager 眼里「不存在」，会被当成还没有文件去创建，
        // 结果顺着链接在目录外建出目标
        guard !AISafePath.isSymbolicLink(url) else { throw Failure.symbolicLinkRejected(url.path) }
        if manager.fileExists(atPath: url.path) {
            try validateExistingFile(url)
        } else {
            guard manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw Failure.cannotOpen(url.path)
            }
        }
        // 可读可写地打开：接着上一次的序号往下编要先读文件尾部，只写打开的句柄读不了，非空文件每次重开都会失败
        guard let opened = try? FileHandle(forUpdating: url) else { throw Failure.cannotOpen(url.path) }
        do {
            let (size, tail) = try AIAuditLog.readTail(opened)
            handle = opened
            currentBytes = Int64(size)
            // 最后一行没写完（进程在写到一半时退出）：先补一个换行把它收掉。不补的话下一条记录会紧接在残行后面，
            // 两段拼成一条坏行，重启后写的第一条记录就读不回来了（#163）
            if let last = tail.last, last != 0x0A {
                try opened.write(contentsOf: Data([0x0A]))
                currentBytes += 1
            }
        } catch {
            try? opened.close()
            handle = nil
            throw Failure.cannotOpen(url.path)
        }
    }

    private func writeLocked(_ line: Data) -> Bool {
        if currentBytes > 0, currentBytes + Int64(line.count) > options.maximumFileBytes {
            do {
                try rotateLocked()
            } catch let failure as Failure {
                // 轮转没成功就继续写当前文件：宁可超出上限，不丢审计
                writeFailure = failure
            } catch {
                writeFailure = .cannotWrite("rotation_failed")
            }
        }
        guard let handle else {
            writeFailure = .cannotOpen(fileURL.path)
            return false
        }
        do {
            try handle.write(contentsOf: line)
            currentBytes += Int64(line.count)
            return true
        } catch {
            writeFailure = .cannotWrite(fileURL.path)
            return false
        }
    }

    /// 当前文件改名为备份，再开一个新文件。备份的位置上是符号链接（含悬空链接）时拒绝轮转；
    /// 其他任何一步失败都退回继续写原文件。失败原因经抛出交给调用方记进 lastWriteFailure。
    ///
    /// 轮转换的是文件，不是计数：两条路径上的 openCurrentFile 都不动 nextSequence。触发轮转的那条记录已经领了号，
    /// 新文件是空的，改名没成时原文件里也还没有它；照文件重算的话，下一条会拿到同一个号（#368）。
    private func rotateLocked() throws {
        guard let current = handle else { throw Failure.cannotOpen(fileURL.path) }
        let rotated = rotatedFileURL
        let manager = FileManager.default
        // 先按路径本身查链接：悬空链接 fileExists 查不到，改名会把它盖掉，看不出来有人动过这里
        guard !AISafePath.isSymbolicLink(rotated) else { throw Failure.symbolicLinkRejected(rotated.path) }
        if manager.fileExists(atPath: rotated.path) {
            guard AISafePath.isRegularFile(rotated) else { throw Failure.notRegularFile(rotated.path) }
            do { try manager.removeItem(at: rotated) } catch { throw Failure.cannotWrite(rotated.path) }
        }
        try? current.close()
        handle = nil
        do {
            try manager.moveItem(at: fileURL, to: rotated)
        } catch {
            try? openCurrentFile()
            throw Failure.cannotWrite(rotated.path)
        }
        try openCurrentFile()
    }

    // MARK: 序号恢复

    private typealias SequenceFloor = (highest: Int64, lines: Int64)

    /// 打开时读取尾部残行、恢复序号时分块读取的单次字节数。
    private static let sequenceScanBytes: UInt64 = 65_536

    /// 接着往下编的起点：保留的两份文件里读得出的最高序号加一。只在打开日志时做一次。
    ///
    /// 两份都要看。轮转之后当前文件是新的，进程如果在写下一条之前退出，重开时它是空的，连文件都可能还没建出来；
    /// 以前只看当前文件，序号就从 1 重新开始，与备份里的记录重号（#368）。
    /// 备份只读不写，沿用读取时的同一套校验。能打开的文件必须扫描完成；读取失败时不能用部分结果继续编号。
    /// 下限已经到了 Int64 上限：再往下编不出不重复的号，之后每一条都拒写。
    private func recoverSequence() throws {
        var floor = SequenceFloor(0, 0)
        if let handle {
            do { floor = try AIAuditLog.sequenceFloor(of: handle) }
            catch { throw Failure.cannotOpen(fileURL.path) }
        }
        if FileManager.default.fileExists(atPath: rotatedFileURL.path),
           (try? validateExistingFile(rotatedFileURL)) != nil {
            guard let rotated = try? FileHandle(forReadingFrom: rotatedFileURL) else {
                throw Failure.cannotOpen(rotatedFileURL.path)
            }
            defer { try? rotated.close() }
            do {
                let backup = try AIAuditLog.sequenceFloor(of: rotated)
                floor = (max(floor.highest, backup.highest), max(floor.lines, backup.lines))
            } catch {
                throw Failure.cannotOpen(rotatedFileURL.path)
            }
        }
        let highest = max(floor.highest, floor.lines)
        if highest == Int64.max {
            sequenceExhausted = true
            writeFailure = .cannotWrite("sequence_exhausted")
        } else {
            nextSequence = highest + 1
        }
    }

    /// 文件末尾最多 64 KiB 与文件大小。读完句柄仍停在末尾。
    private static func readTail(_ handle: FileHandle) throws -> (size: UInt64, tail: Data) {
        let size = try handle.seekToEnd()
        guard size > 0 else { return (0, Data()) }
        try handle.seek(toOffset: size > sequenceScanBytes ? size - sequenceScanBytes : 0)
        let tail = try handle.readToEnd() ?? Data()
        try handle.seekToEnd()
        return (size, tail)
    }

    /// 一份已经打开的文件里读得出的序号下限。最高序号可能因旧版轮转而在任意位置，必须看完整份文件；
    /// 分块读取并只保留当前行，避免超大文件再占一份等体积内存。读完句柄仍停在末尾。
    private static func sequenceFloor(of handle: FileHandle) throws -> SequenceFloor {
        var floor: SequenceFloor = (0, 0)
        var line = Data()
        defer { _ = try? handle.seekToEnd() }
        try handle.seek(toOffset: 0)
        while let chunk = try handle.read(upToCount: Int(sequenceScanBytes)), !chunk.isEmpty {
            var remainder = chunk[...]
            while let newline = remainder.firstIndex(of: 0x0A) {
                line.append(remainder[..<newline])
                consumeSequenceLine(line, into: &floor)
                line.removeAll(keepingCapacity: true)
                remainder = remainder[remainder.index(after: newline)...]
            }
            line.append(remainder)
        }
        if !line.isEmpty { consumeSequenceLine(line, into: &floor) }
        return floor
    }

    /// 一行完整或末尾残缺内容都计入行数下限；只有完整合法 JSON 的正序号参与最高值。
    private static func consumeSequenceLine(_ line: Data, into floor: inout SequenceFloor) {
        floor.lines += 1
        var piece = line
        if piece.last == 0x0D { piece.removeLast() }
        if let sequence = (try? AIJSON.decode(piece))?["seq"].intValue, sequence > floor.highest {
            floor.highest = sequence
        }
    }

    static func parse(_ data: Data) -> [AIAuditRecord] {
        var records: [AIAuditRecord] = []
        for piece in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            var line = Data(piece)
            if line.last == 0x0D { line.removeLast() }
            // 坏行跳过：日志是追加写的，最后一行可能是写到一半的
            if let value = try? AIJSON.decode(line), let record = AIAuditRecord.fromJSON(value) {
                records.append(record)
            }
        }
        return records
    }

    static func apply(_ query: Query, to records: [AIAuditRecord]) -> [AIAuditRecord] {
        var kept = records.filter { record in
            (query.session == nil || record.sessionID == query.session)
                && (query.since == nil || record.timestamp >= query.since!)
                && (query.until == nil || record.timestamp < query.until!)
        }
        kept.sort { ($0.timestamp, $0.sequence) < ($1.timestamp, $1.sequence) }
        if query.newestFirst { kept.reverse() }
        if let limit = query.limit { kept = Array(kept.prefix(max(0, limit))) }
        return kept
    }
}
