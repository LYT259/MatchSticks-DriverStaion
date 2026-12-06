import Foundation

// MARK: - 六位房间码（ADR-0017 §2）
//
// 房间码按字符串处理：恰好 6 个 ASCII 数字，前导零是房间码的一部分，不能省略，也不能当整数改写。
// 它只用来找到房间，不是机器人目标、安全凭证或使能许可。

public struct MatchRoomCode: Sendable, Hashable, CustomStringConvertible {
    public let rawValue: String

    public init?(_ raw: String) {
        guard MatchRoomCode.isValid(raw) else { return nil }
        rawValue = raw
    }

    /// 调用方保证 raw 合法（例如刚生成的码）。
    init(verified raw: String) {
        rawValue = raw
    }

    public var description: String { rawValue }

    public static func isValid(_ raw: String) -> Bool {
        raw.utf8.count == 6 && raw.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// 用注入的随机源在 000000…999999 之间均匀抽取。
    /// 同一种子的同一个生成器必然给出同一个码；抽样不取模，前导零不会被改写。
    public static func generate<G: RandomNumberGenerator>(using generator: inout G) -> MatchRoomCode {
        let value = MatchRoomRandom.draw(below: 1_000_000, using: &generator)
        return MatchRoomCode(verified: Self.padded(value))
    }

    /// 系统随机源。
    public static func generate() -> MatchRoomCode {
        var generator = SystemRandomNumberGenerator()
        return generate(using: &generator)
    }

    /// 0…999999 → 六位数字，不足六位前面补 0。
    static func padded(_ value: UInt64) -> String {
        var digits = [UInt8](repeating: 0x30, count: 6)
        var remainder = value
        var index = digits.count - 1
        while index >= 0 {
            digits[index] = 0x30 + UInt8(remainder % 10)
            remainder /= 10
            index -= 1
        }
        return String(decoding: digits, as: UTF8.self)
    }
}

// MARK: - 随机源

enum MatchRoomRandom {
    /// [0, bound) 的均匀抽取。拒绝采样而不是取模：bound 不是 2 的幂时取模会让小值更常见。
    static func draw<G: RandomNumberGenerator>(below bound: UInt64, using generator: inout G) -> UInt64 {
        precondition(bound > 1, "随机抽取的范围至少要有两个值")
        // limit 是 UInt64 范围内 bound 的最大整数倍；落在 [0, limit) 的值对 bound 取模没有偏置。
        let limit = UInt64.max - UInt64.max % bound
        while true {
            let value = generator.next()
            if value < limit { return value % bound }
        }
    }

    /// 非零随机数（房间标识、成员凭证都用 0 表示「没有」）。
    static func nonZero<G: RandomNumberGenerator>(using generator: inout G) -> UInt64 {
        var value = generator.next()
        while value == 0 { value = generator.next() }
        return value
    }
}

/// 可复现的随机生成器（SplitMix64）。用于「给定种子可复现」的测试与诊断；
/// 生产默认用系统随机源。
public struct MatchRoomSeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 房间状态机用的随机源：建房取房间码与房间标识，入房取成员凭证，都从它抽取。
/// 需要复现时注入带种子的生成器：
/// `MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 42))`。
public struct MatchRoomRandomSource: RandomNumberGenerator, @unchecked Sendable {
    // 生成器的状态放在这个类里，值类型只是它的一张句柄：所有副本共用同一份状态，
    // 可能被多个线程同时抽样（系统随机源就是一个全局共享的实例）。读写一律在锁里。
    private final class Storage {
        private let lock = NSLock()
        private let draw: () -> UInt64

        init(draw: @escaping () -> UInt64) { self.draw = draw }

        func next() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return draw()
        }
    }

    private let storage: Storage

    /// 用任意生成器作源。生成器被这个随机源独占，之后每次抽样都顺着它的序列往下走。
    public init<G: RandomNumberGenerator>(seeded generator: G) {
        var state = generator
        storage = Storage { state.next() }
    }

    /// 系统随机源。
    public static let system = MatchRoomRandomSource(seeded: SystemRandomNumberGenerator())

    public mutating func next() -> UInt64 { storage.next() }

    public func roomCode() -> MatchRoomCode {
        var source = self
        return MatchRoomCode.generate(using: &source)
    }

    public func roomID() -> MatchRoomID {
        var source = self
        return MatchRoomID(rawValue: MatchRoomRandom.nonZero(using: &source))
    }

    public func resumeToken() -> MatchRoomResumeToken {
        var source = self
        return MatchRoomResumeToken(rawValue: MatchRoomRandom.nonZero(using: &source))
    }
}
