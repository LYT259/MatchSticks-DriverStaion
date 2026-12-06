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
