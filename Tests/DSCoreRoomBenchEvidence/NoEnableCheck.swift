// DSCoreRoomBenchEvidence — 「这段时间里不该有使能包」的判定。
//
// 先看证据站不站得住、全不全，再数使能包。记录是空的、有判读不了的包、有坏行或缺时间戳的行、时间逆序，
// 或者窗口里有一段根本没有控制包，这时数出来的 0 个使能包不是「没有使能」，是「没看到」，一律不通过。
// 控制环只要进程活着就每 20 ms 发一个包，与使能、连接状态都无关，所以一段完整的窗口里不该有大的空档。
import Foundation

public enum NoEnableCheck {
    /// 窗口里相邻两个控制包之间、以及窗口两端，允许的最大空档：1 秒。控制环 20 ms 一拍，实测最大间隔约 106 ms，留了约十倍余量。
    public static let allowedGap: UInt64 = 1_000_000_000

    public struct Verdict: Equatable, Sendable {
        public var passed: Bool
        /// 起算点之后看到的使能包个数。
        public var enabledPackets: Int
        /// 窗口 [from, to] 里能判读的控制包个数。
        public var packets: Int
        /// 起算点之后首个使能包的时刻；没有使能包时为 nil。
        public var firstEnabledPacket: UInt64?
        /// 不通过的原因，可能有几条；通过时是空的。
        public var problems: [String]

        public init(passed: Bool, enabledPackets: Int, packets: Int, firstEnabledPacket: UInt64?, problems: [String]) {
            self.passed = passed
            self.enabledPackets = enabledPackets
            self.packets = packets
            self.firstEnabledPacket = firstEnabledPacket
            self.problems = problems
        }
    }

    /// 窗口本身定不下来的时候（例如找不到起算点）：直接判不通过，原因照给。
    public static func rejected(_ problems: [String]) -> Verdict {
        Verdict(passed: false, enabledPackets: 0, packets: 0, firstEnabledPacket: nil, problems: problems)
    }

    /// 只看「证据盖住窗口」这一半：窗口里得有能判读的控制包，开头、相邻两包之间、结尾都不能有超过容差的空档。
    /// 不看使能包。给「这段时间里本该有使能包、只要求记录连续」的窗口用——例如干净局里参赛实例从开赛命令到收场的整份记录：
    /// 记录中途断过再接上，四个切点都还在、只是落到恢复之后的那一包，同步统计会被悄悄带偏（#354）。
    /// 返回不通过的原因，可能有几条；通过时是空的。
    public static func coverage(_ read: ControlRecordRead, from: UInt64, to: UInt64) -> [String] {
        var problems: [String] = []
        func milliseconds(_ nanoseconds: Int64) -> String { String(format: "%.0f", Double(nanoseconds) / 1_000_000) }
        func secondsAfterStart(_ at: UInt64) -> String {
            String(format: "%.2f", Double(EvidenceArithmetic.difference(at, from)) / 1_000_000_000)
        }
        let limit = Int64(bitPattern: allowedGap)

        guard let first = read.packets.first, let last = read.packets.last else {
            return ["窗口里没有能判读的控制包（读到 \(read.files) 个记录文件）"]
        }
        var previous: UInt64?
        for at in read.packets.map(\.at) {
            if let before = previous {
                // 相减带饱和：时刻离谱的坏证据只会算出超限的空档，不会溢出崩溃
                let gap = EvidenceArithmetic.difference(at, before)
                if gap > limit { problems.append("窗口开始 \(secondsAfterStart(before)) 秒之后断了 \(milliseconds(gap)) ms，这一段没有控制包") }
            }
            previous = at
        }
        let head = EvidenceArithmetic.difference(first.at, from)
        if head > limit { problems.append("窗口开始 \(milliseconds(head)) ms 后才有第一个控制包") }
        let tail = EvidenceArithmetic.difference(to, last.at)
        if tail > limit { problems.append("最后一个控制包离窗口结束还有 \(milliseconds(tail)) ms，记录断了") }
        return problems
    }

    /// 证据的要求覆盖整个窗口 [from, to]：记录要站得住，而且要盖住窗口的每一段。
    /// 使能包只数 `countFrom` 之后的（默认从窗口起点数）——「事件那一瞬还在使能的最后一个常规包不算」的窗口用得上。
    public static func verdict(_ read: ControlRecordRead, from: UInt64, to: UInt64, countFrom: UInt64? = nil) -> Verdict {
        let countingFrom = countFrom ?? from
        let enabled = read.packets.filter { $0.enabled && $0.at >= countingFrom }
        var problems: [String] = []

        // 证据站得住：坏行与缺时间戳不分窗口（它们没法确定时刻，整份记录都得打折看），判读不了只看窗口里的
        if read.unparseableLines > 0 { problems.append("记录里有 \(read.unparseableLines) 行不是合法 JSON") }
        if read.missingTimestamp > 0 { problems.append("记录里有 \(read.missingTimestamp) 个控制包缺时间戳或时间戳无效") }
        if !read.unreadable.isEmpty { problems.append("窗口里有 \(read.unreadable.count) 个控制包判读不了（没有使能位或模式）") }
        if read.outOfOrder > 0 { problems.append("窗口里有 \(read.outOfOrder) 处控制包时间逆序") }
        if read.reversedTimestamps > 0 { problems.append("记录里有 \(read.reversedTimestamps) 处控制包时间逆序（不限窗口）") }

        // 证据盖住整个窗口：开头、相邻两包之间、结尾都不能有超过容差的空档
        problems += coverage(read, from: from, to: to)

        if !enabled.isEmpty { problems.append("出现了 \(enabled.count) 个使能包") }
        return Verdict(passed: problems.isEmpty, enabledPackets: enabled.count, packets: read.packets.count,
                       firstEnabledPacket: enabled.first?.at, problems: problems)
    }
}
