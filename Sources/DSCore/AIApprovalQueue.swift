import Foundation

/// 宿主持有唯一实例，与使能、策略、租约共用宿主状态锁。令牌不序列化，也不交给 IPC。
public final class AIApprovalQueue {
    public static let capacity = 16
    public static let pendingTTL: TimeInterval = 30
    public static let tokenTTL: TimeInterval = 2

    public struct Request: Sendable {
        public var session: String
        public var method: String
        public var target: String
        public var params: AIJSON
        public var leaseID: Int64?

        public init(session: String, method: String, target: String, params: AIJSON, leaseID: Int64?) {
            self.session = session
            self.method = method
            self.target = target
            self.params = params
            self.leaseID = leaseID
        }

        fileprivate var json: AIJSON {
            ["session": .string(session), "method": .string(method), "target": .string(target),
             "params": params, "leaseId": leaseID.map(AIJSON.int) ?? .null]
        }
    }

    public struct Token {
        fileprivate let id: String
        fileprivate let bytes: [UInt8]
    }

    private struct Entry {
        let id: String
        let request: Request
        let binding: Data
        var deadline: TimeInterval
        var token: Token?
    }

    private var entries: [Entry] = []
    private let clock: any AIMonotonicClock
    private let random: (Int) -> [UInt8]?
    private var previous: TimeInterval = 0
    private static let invalid = AIDenial(code: .rejectedByApproval, reason: "approval_invalid_or_expired")

    public init(clock: any AIMonotonicClock = AISystemMonotonicClock(),
                random: @escaping (Int) -> [UInt8]? = { SocketCompat.secureRandomBytes($0) }) {
        self.clock = clock
        self.random = random
    }

    private func prune() -> TimeInterval {
        let now = clock.now()
        guard now.isFinite, now >= previous else {
            invalidateAll()
            return .infinity
        }
        previous = now
        entries.removeAll { $0.deadline <= now }
        return now
    }

    public var pending: [AIJSON] {
        let now = prune()
        return entries.compactMap { entry in
            guard entry.token == nil else { return nil }
            let rawRequestJson: AIJSON = String(data: entry.binding, encoding: .utf8).map(AIJSON.string) ?? .null
            let rawParamsJson: AIJSON = .string(AIJSON.encodeToString(entry.request.params))
            return [
                "id": .string(entry.id),
                "request": entry.request.json,
                "rawRequestJson": rawRequestJson,
                "rawParamsJson": rawParamsJson,
                "secondsRemaining": .double(entry.deadline - now),
                "untrusted": true,
            ]
        }
    }

    public var hasRequests: Bool { _ = prune(); return !entries.isEmpty }

    public func enqueue(_ request: Request) throws -> String {
        let now = prune()
        guard entries.count < Self.capacity else {
            throw AIDenial(code: .exceededLimit, reason: "approval_queue_full")
        }
        let binding = AIJSON.encode(request.json)
        guard now.isFinite, !request.session.isEmpty, !request.target.isEmpty,
              !request.method.isEmpty, request.params.objectValue != nil, binding.count <= 16_384,
              (try? AIJSON.decode(binding)) == request.json,
              let bytes = random(16), bytes.count == 16 else { throw Self.invalid }
        let id = Data(bytes).base64EncodedString()
        guard !entries.contains(where: { $0.id == id }) else { throw Self.invalid }
        entries.append(Entry(id: id, request: request, binding: binding, deadline: now + Self.pendingTTL))
        return id
    }

    public func approve(_ id: String) throws -> Token {
        let now = prune()
        guard let index = entries.firstIndex(where: { $0.id == id && $0.token == nil }),
              let bytes = random(32), bytes.count == 32 else { throw Self.invalid }
        let token = Token(id: id, bytes: bytes)
        entries[index].token = token
        entries[index].deadline = min(entries[index].deadline, now + Self.tokenTTL)
        return token
    }

    public func reject(_ id: String) throws {
        _ = prune()
        guard let index = entries.firstIndex(where: { $0.id == id && $0.token == nil }) else { throw Self.invalid }
        entries.remove(at: index)
    }

    /// 即使参数不匹配也销毁令牌。按规范化 JSON 字节比较，避免 Unicode 等价或整数/浮点混淆。
    public func consume(_ token: Token, for request: Request) -> Bool {
        _ = prune()
        guard let index = entries.firstIndex(where: { $0.id == token.id }) else { return false }
        let entry = entries.remove(at: index)
        guard let issued = entry.token else { return false }
        return AIConstantTime.equal(issued.bytes, token.bytes) && entry.binding == AIJSON.encode(request.json)
    }

    /// 仅供原来的 IPC 调用继续等待。没有重新入队的分支。
    func finish(_ id: String, request: Request) throws -> Bool {
        _ = prune()
        guard let entry = entries.first(where: { $0.id == id }) else { throw Self.invalid }
        guard let token = entry.token else { return false }
        guard consume(token, for: request) else { throw Self.invalid }
        return true
    }

    public func invalidate(session: String) { entries.removeAll { $0.request.session == session } }
    public func invalidateAll() { entries.removeAll() }
}
