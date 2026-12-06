import Foundation
import DSCore

// MARK: 六位房间码与随机源：前导零、可复现（ADR-0017 §2）

func matchRoomCodeTests() {
    // 解析：只认恰好 6 个 ASCII 数字，前导零属于房间码本身
    check(MatchRoomCode("004207")?.rawValue == "004207", "six digits with leading zeros parse unchanged")
    check(MatchRoomCode("000000")?.rawValue == "000000", "all zeros is a valid code and stays six zeros")
    check(MatchRoomCode("999999")?.rawValue == "999999", "the largest code parses")
    check(MatchRoomCode("004207").map { "\($0)" } == "004207", "printing a room code keeps its leading zeros")
    for bad in ["", "12345", "1234567", "12345a", "123 456", " 123456", "123456 ", "１２３４５６", "-12345", "+12345"] {
        check(MatchRoomCode(bad) == nil, "not a room code: \(bad.debugDescription)")
    }

    // 可复现：同一种子的同一个生成器必然给出同一串房间码
    var first = MatchRoomSeededGenerator(seed: 42)
    var second = MatchRoomSeededGenerator(seed: 42)
    let series = (0..<32).map { _ in MatchRoomCode.generate(using: &first) }
    let replay = (0..<32).map { _ in MatchRoomCode.generate(using: &second) }
    check(series == replay, "the same seed produces the same 32 room codes")
    var other = MatchRoomSeededGenerator(seed: 43)
    let different = (0..<32).map { _ in MatchRoomCode.generate(using: &other) }
    check(series != different, "a different seed produces a different sequence")
    check(series.allSatisfy { $0.rawValue.count == 6 && MatchRoomCode($0.rawValue) != nil },
          "every generated code is six ASCII digits")

    // 前导零：约十分之一的码以 0 开头，逐个都能原样往返
    var scanner = MatchRoomSeededGenerator(seed: 7)
    var leadingZero: [MatchRoomCode] = []
    for _ in 0..<4000 {
        let code = MatchRoomCode.generate(using: &scanner)
        if code.rawValue.hasPrefix("0") { leadingZero.append(code) }
    }
    check(leadingZero.count >= 300 && leadingZero.count <= 500,
          "about a tenth of the codes keep a leading zero (got \(leadingZero.count) of 4000)")
    check(leadingZero.allSatisfy { $0.rawValue.count == 6 && MatchRoomCode($0.rawValue) == $0 },
          "a leading-zero code survives a round trip through the string type")

    // 均匀：首位数字 0–9 各约占十分之一（拒绝采样，不取模）
    var generator = MatchRoomSeededGenerator(seed: 0xABCD)
    var firstDigit = [Int](repeating: 0, count: 10)
    let draws = 50_000
    for _ in 0..<draws {
        let code = MatchRoomCode.generate(using: &generator)
        firstDigit[(Int(code.rawValue.utf8.first ?? 48) - 48) % 10] += 1
    }
    for digit in 0..<10 {
        let share = Double(firstDigit[digit]) / Double(draws)
        check(share > 0.085 && share < 0.115, "first digit \(digit) appears in \(Int(share * 1000))‰ of codes")
    }

    // 随机源：房间标识、房间码、成员凭证走同一个种子序列，且从不为 0
    let sourceA = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 99))
    let sourceB = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 99))
    let sequenceA = (0..<6).map { _ in (sourceA.roomID(), sourceA.roomCode(), sourceA.resumeToken()) }
    let sequenceB = (0..<6).map { _ in (sourceB.roomID(), sourceB.roomCode(), sourceB.resumeToken()) }
    check(sequenceA.map(\.0) == sequenceB.map(\.0) && sequenceA.map(\.1) == sequenceB.map(\.1)
          && sequenceA.map(\.2) == sequenceB.map(\.2),
          "a seeded random source replays room IDs, codes and tokens")
    check(sequenceA.allSatisfy { $0.0.rawValue != 0 && $0.2.rawValue != 0 }, "room IDs and resume tokens are never zero")
    check(Set(sequenceA.map { $0.2 }).count == 6, "six resume tokens from one source are all different")
    let systemCodes = (0..<5).map { _ in MatchRoomCode.generate() }
    check(Set(systemCodes).count > 1, "the system random source does not repeat itself")

    // 时间参数：彼此之间必须自洽
    check(MatchRoomTimings().isValid, "the provisional default timings are self-consistent")
    check(!MatchRoomTimings(memberTimeout: 0.5).isValid, "a member timeout shorter than the heartbeat interval is rejected")
    check(!MatchRoomTimings(hostTimeout: 1).isValid, "a host timeout equal to the heartbeat interval is rejected")
    check(!MatchRoomTimings(roomLostTimeout: 5).isValid, "a room-lost timeout shorter than the host timeout is rejected")
    check(!MatchRoomTimings(reservationRetention: 4).isValid, "a reservation shorter than the member timeout is rejected")
    check(!MatchRoomTimings(startLead: 0).isValid, "a zero start lead is rejected")
    check(!MatchRoomTimings(startLead: 61).isValid, "a start lead beyond what members accept is rejected")
    check(!MatchRoomTimings(armingInterval: 2).isValid, "an arming interval longer than the heartbeat interval is rejected")
    check(!MatchRoomTimings(joinTimeout: 1).isValid, "a join timeout equal to the heartbeat interval is rejected")
    check(MatchRoomTimings(startLead: 60).isValid, "a 60-second start lead is accepted")

    // 系统单调时钟只增不减
    let clock = MatchRoomSystemClock()
    let earlier = clock.now()
    var latest = earlier
    for _ in 0..<2000 { latest = max(latest, clock.now()) }
    check(earlier > 0 && latest >= earlier, "the system clock is monotonic within a process")
}

// MARK: - 数值边界：离谱的时间参数与时钟读数只判不合法，不让进程崩溃

private struct RoomFixedClock: MatchRoomClock {
    let time: TimeInterval
    func now() -> TimeInterval { time }
}

func matchRoomNumericLimitsTests() {
    // 时间参数的提前量要在成员端接受的范围内（1 毫秒 – 60 秒）。
    // 大到离谱但有限的值以前会先转成 Int64 再比：转换本身溢出，进程直接崩溃。
    for (lead, tolerance) in [(1e18, 0.5), (1e300, 0.5), (Double.greatestFiniteMagnitude, 0.5), (60.001, 0.5),
                              (0.0005, 0.0001), (-5, 0.5), (61, 0.5)] {
        check(!MatchRoomTimings(startLead: lead, startTolerance: tolerance).isValid,
              "a start lead of \(lead) s is rejected, not trapped")
    }
    for odd in [Double.nan, .infinity, -.infinity] {
        check(!MatchRoomTimings(startLead: odd).isValid, "a non-finite start lead is rejected")
    }
    for (lead, tolerance) in [(0.001, 0.0004), (60, 0.5), (60.0004, 0.5)] {
        check(MatchRoomTimings(startLead: lead, startTolerance: tolerance).isValid,
              "a start lead of \(lead) s is still accepted (the accepted range is unchanged)")
    }

    // 房主时钟离谱：毫秒数饱和到 UInt64 的上限，不崩溃
    var absurd = MatchRoomHost(random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 11)),
                               clock: RoomFixedClock(time: 1e300))
    _ = absurd.createRoom(name: "DS H")
    var hostNowMs: UInt64?
    for output in absurd.setReady(true) {
        if case .transmit(.event(.snapshot(let header, _))) = output { hostNowMs = header.hostNowMs }
    }
    check(hostNowMs == UInt64.max,
          "a host clock beyond the UInt64 millisecond range saturates instead of trapping (got \(hostNowMs.map(String.init) ?? "no snapshot"))")
    var startAtMs: UInt64?
    for output in absurd.startMatch() {
        if case .transmit(.event(.matchStarted(_, let match, _))) = output { startAtMs = match.startAtMs }
    }
    check(startAtMs == UInt64.max, "the unified start instant saturates the same way")
    check(absurd.currentMatch?.isValid == true, "and the match it produces is still a structurally valid one")
    for odd in [-5.0, Double.nan, 0.0004] {
        var host = MatchRoomHost(clock: RoomFixedClock(time: odd))
        _ = host.createRoom(name: "DS H")
        var seen: UInt64?
        for output in host.setReady(true) {
            if case .transmit(.event(.snapshot(let header, _))) = output { seen = header.hostNowMs }
        }
        check(seen == 0, "a host clock reading \(odd) s comes out as 0 ms")
    }
}

// MARK: - 随机源：多线程同时抽样不丢不重，单线程带种子逐次可复现

/// 读出当前值与写下新值之间睡一小会儿的计数器。
/// 不加锁的话，多个线程共用一个随机源时几乎必然读到同一个状态、吐出重复值。
private struct RoomSlowCounter: RandomNumberGenerator {
    private var state: UInt64

    init(state: UInt64) { self.state = state }

    mutating func next() -> UInt64 {
        let value = state
        Thread.sleep(forTimeInterval: 0.00005)
        state = value &+ 1
        return value
    }
}

/// 多线程收集结果用的小盒子。
private final class RoomDrawBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []

    func push(_ value: Value) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var all: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

/// 开 `threads` 个线程，每个线程调用 `draw` `perThread` 次，全部返回后交出所有结果。
private func roomDrawConcurrently<Value>(threads: Int, perThread: Int, _ draw: @escaping () -> Value) -> [Value] {
    let box = RoomDrawBox<Value>()
    let total = threads * perThread
    for _ in 0..<threads {
        Thread.detachNewThread {
            for _ in 0..<perThread { box.push(draw()) }
        }
    }
    let deadline = Date().addingTimeInterval(60)
    while box.all.count < total, Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
    return box.all
}

func matchRoomRandomSourceConcurrencyTests() {
    let threads = 8
    let perThread = 60

    // 共用一个带种子的源：每一次抽样都要各自把状态推进一次。
    // 抽样次数不多：慢计数器每次都要睡一小会儿，而 Windows 上一次睡眠可能长达十几毫秒。
    let shared = MatchRoomRandomSource(seeded: RoomSlowCounter(state: 1_000))
    let values = roomDrawConcurrently(threads: threads, perThread: perThread) {
        var source = shared
        return source.next()
    }
    let distinct = Set(values).count
    check(values.count == threads * perThread, "every draw completed (\(values.count) of \(threads * perThread))")
    check(distinct == values.count,
          "no two draws from one source shared by \(threads) threads return the same value (\(values.count - distinct) duplicates)")
    check(values.allSatisfy { (UInt64(1_000)..<UInt64(1_000 + threads * perThread)).contains($0) },
          "the state moved forward exactly once per draw: the draws form one unbroken run")

    // 系统随机源是全局共享的一个实例：多线程同时取房间标识、凭证、房间码，结果必须合法且互不重复
    let systemDraws = threads * 300
    let ids = roomDrawConcurrently(threads: threads, perThread: 300) { MatchRoomRandomSource.system.roomID() }
    let tokens = roomDrawConcurrently(threads: threads, perThread: 300) { MatchRoomRandomSource.system.resumeToken() }
    let codes = roomDrawConcurrently(threads: 4, perThread: 200) { MatchRoomRandomSource.system.roomCode() }
    check(ids.count == systemDraws && ids.allSatisfy({ $0.rawValue != 0 }) && Set(ids.map(\.rawValue)).count == ids.count,
          "room IDs drawn from the shared system source in parallel are all non-zero and all different")
    check(tokens.count == systemDraws && tokens.allSatisfy({ $0.rawValue != 0 })
          && Set(tokens.map(\.rawValue)).count == tokens.count,
          "resume tokens drawn from the shared system source in parallel are all non-zero and all different")
    check(codes.count == 800 && codes.allSatisfy { MatchRoomCode($0.rawValue) != nil },
          "room codes drawn from the shared system source in parallel are all six ASCII digits")

    // 单线程、带种子：包装前后逐次相同
    var bare = MatchRoomSeededGenerator(seed: 0x5EED)
    var wrapped = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 0x5EED))
    let expected = (0..<4_000).map { _ in bare.next() }
    let actual = (0..<4_000).map { _ in wrapped.next() }
    check(actual == expected, "a seeded source hands out exactly the sequence of the generator it wraps, draw for draw")
}
