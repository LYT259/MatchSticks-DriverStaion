import Foundation

// MARK: - 诊断记录上传队列：纯状态机（平台无关，Tauri 版可直接复用）
//
// 规则（ADR-0011）：排队上限 50 份 / 14 天，超出丢最旧；失败后按 1 分钟 → 5 → 15 → 60 分钟（封顶）退避；
// 网络路径变化时全部立即可试；关掉共享 = 清空。真正的上传、计时与网络监听在应用层。
// 状态是可序列化的值类型，应用层负责落盘与恢复。

public struct DiagnosticsQueueState: Codable, Equatable, Sendable {
    public struct Item: Codable, Equatable, Sendable {
        /// 会话 id（= Outbox 里文件名的主干）
        public var id: String
        public var fileName: String
        public var createdAt: Date
        public var attempts: Int
        /// nil = 可以立刻尝试
        public var nextAttemptAt: Date?
        public var lastError: String?

        public init(id: String, fileName: String, createdAt: Date, attempts: Int = 0,
                    nextAttemptAt: Date? = nil, lastError: String? = nil) {
            self.id = id
            self.fileName = fileName
            self.createdAt = createdAt
            self.attempts = attempts
            self.nextAttemptAt = nextAttemptAt
            self.lastError = lastError
        }
    }

    public var items: [Item] = []
    /// 本机累计上传成功数（给设置页的状态行看）
    public var uploadedCount = 0

    public init() {}
}

public enum DiagnosticsQueue {
    public static let maxItems = 50
    public static let maxAge: TimeInterval = 14 * 86_400
    /// 第 n 次失败之后等多久
    static let backoffTable: [TimeInterval] = [60, 300, 900, 3600]

    public static func backoff(afterFailedAttempts attempts: Int) -> TimeInterval {
        backoffTable[min(max(attempts, 1), backoffTable.count) - 1]
    }

    /// 入队；同一 id 已在队列里则不重复。返回因超限被挤掉的条目。
    @discardableResult
    public static func add(_ item: DiagnosticsQueueState.Item, to state: inout DiagnosticsQueueState, now: Date) -> [DiagnosticsQueueState.Item] {
        guard !state.items.contains(where: { $0.id == item.id }) else { return [] }
        state.items.append(item)
        return trim(&state, now: now)
    }

    /// 现在轮到哪一份：先到先试，到期的才算。
    public static func nextDue(in state: DiagnosticsQueueState, now: Date) -> DiagnosticsQueueState.Item? {
        state.items.first { ($0.nextAttemptAt ?? .distantPast) <= now }
    }

    /// 下一份到期的时刻（给计时器用）；队列为空或全部立即可试时为 nil。
    public static func nextWake(in state: DiagnosticsQueueState, now: Date) -> Date? {
        let future = state.items.compactMap(\.nextAttemptAt).filter { $0 > now }
        return future.min()
    }

    public static func recordFailure(id: String, error: String, retry: Bool, in state: inout DiagnosticsQueueState, now: Date) {
        guard let index = state.items.firstIndex(where: { $0.id == id }) else { return }
        if retry {
            state.items[index].attempts += 1
            state.items[index].nextAttemptAt = now.addingTimeInterval(backoff(afterFailedAttempts: state.items[index].attempts))
            state.items[index].lastError = error
        } else {
            // 服务端明确拒绝（格式不对、太大）：重试也不会被收，直接出队
            state.items.remove(at: index)
        }
    }

    public static func recordSuccess(id: String, in state: inout DiagnosticsQueueState) {
        state.items.removeAll { $0.id == id }
        state.uploadedCount += 1
    }

    /// 网络路径变化：全部立即可试。
    public static func wake(_ state: inout DiagnosticsQueueState) {
        for index in state.items.indices { state.items[index].nextAttemptAt = nil }
    }

    /// 丢掉超过 maxAge 的条目，返回被丢掉的。
    @discardableResult
    public static func purgeExpired(_ state: inout DiagnosticsQueueState, now: Date) -> [DiagnosticsQueueState.Item] {
        let expired = state.items.filter { now.timeIntervalSince($0.createdAt) > maxAge }
        guard !expired.isEmpty else { return [] }
        state.items.removeAll { item in expired.contains { $0.id == item.id } }
        return expired
    }

    /// 关掉共享：清空，返回被清掉的条目（应用层负责删文件）。
    public static func removeAll(_ state: inout DiagnosticsQueueState) -> [DiagnosticsQueueState.Item] {
        let removed = state.items
        state.items = []
        return removed
    }

    /// 超限（条数或年龄）时从最旧的丢起。
    private static func trim(_ state: inout DiagnosticsQueueState, now: Date) -> [DiagnosticsQueueState.Item] {
        var dropped = purgeExpired(&state, now: now)
        while state.items.count > maxItems, let oldest = state.items.first {
            state.items.removeFirst()
            dropped.append(oldest)
        }
        return dropped
    }

    // MARK: 落盘

    public static func load(from url: URL) -> DiagnosticsQueueState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DiagnosticsQueueState.self, from: data)
    }

    /// 原子写入；失败只返回 false（队列留在内存里，下次再试）。
    public static func save(_ state: DiagnosticsQueueState, to url: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(state) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - 上传体（与接收端约定，ADR-0011「命名即契约」）
//
// 请求体 = 4 字节大端清单长度 + 清单 JSON + 记录文件的 gzip。
// 清单 = {"format":1,"id":…,"begin":{…},"end":{…}}，即记录文件的首行与末行。
// gzip = 10 字节头 + 原始 DEFLATE + CRC-32（小端）+ 原长度（小端）。DEFLATE 本身由平台压缩接口提供。

public enum DiagnosticsUpload {
    public static let formatVersion = 1
    public static let outboxFileExtension = "msdiag"

    public static func frame(manifest: Data, gzip: Data) -> Data {
        var body = Data(capacity: 4 + manifest.count + gzip.count)
        var length = UInt32(truncatingIfNeeded: manifest.count).bigEndian
        withUnsafeBytes(of: &length) { body.append(contentsOf: $0) }
        body.append(manifest)
        body.append(gzip)
        return body
    }

    /// 给原始 DEFLATE 数据套上 gzip 外壳（RFC 1952）。
    public static func gzipContainer(deflate: Data, crc32: UInt32, originalSize: UInt32) -> Data {
        var out = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff])
        out.append(deflate)
        for value in [crc32.littleEndian, originalSize.littleEndian] {
            withUnsafeBytes(of: value) { out.append(contentsOf: $0) }
        }
        return out
    }

    /// IEEE 802.3 CRC-32（gzip 用的那个；校验向量 "123456789" → 0xCBF43926）
    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return ~crc
    }

    /// 从一份已收尾的记录文件取首行与末行拼成清单 JSON；首行不是 begin 或末行不是 end 时返回 nil。
    public static func manifest(forSessionFile url: URL) -> (id: String, json: Data)? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard let first = lines.first, let last = lines.last,
              let begin = try? JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any],
              let end = try? JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any],
              begin["type"] as? String == "begin", end["type"] as? String == "end",
              let id = begin["id"] as? String else { return nil }
        let manifest: [String: Any] = ["format": formatVersion, "id": id, "begin": begin, "end": end]
        guard JSONSerialization.isValidJSONObject(manifest),
              let json = try? JSONSerialization.data(withJSONObject: manifest) else { return nil }
        return (id, json)
    }
}
