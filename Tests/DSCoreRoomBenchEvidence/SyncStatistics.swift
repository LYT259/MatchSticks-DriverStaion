// DSCoreRoomBenchEvidence — 一局的时间表、同步偏差与迟到量。
//
// 同步偏差与迟到量是两个量，不能混：
//   • 同步偏差只在各实例的首个对应控制包之间相减，与时间表无关。时间表整体往后挪，它不变。
//   • 迟到量是某个实例的首个对应控制包比「统一开赛时刻 + 切点的标称偏移」晚多少，与别的实例无关。全体一起晚，同步偏差是 0。
// 两者都以毫秒报出，但相减的时候一律是纳秒：时间表按秒给，只在 nominalOffset 里乘一次 1e9。
import Foundation

/// 一局的四个切点。标称偏移从统一开赛时刻算起。
public enum ScheduleEdge: String, CaseIterable, Sendable {
    case start, transition, teleop, end

    /// sync-deviation.json 的 perRound 里这个切点的键名。
    public var edgeKey: String {
        switch self {
        case .start: return "autoEnable"
        case .transition: return "transitionDisable"
        case .teleop: return "teleopEnable"
        case .end: return "endDisable"
        }
    }

    /// 时间表上这个切点离统一开赛时刻多少纳秒。时长按秒给，秒换成纳秒只在这里做。
    public func nominalOffset(auto: Int, transition: Int, teleop: Int) -> Int64 {
        let seconds: Int
        switch self {
        case .start: seconds = 0
        case .transition: seconds = auto
        case .teleop: seconds = auto + transition
        case .end: seconds = auto + transition + teleop
        }
        return Int64(seconds) * 1_000_000_000
    }
}

public enum SyncStatistics {
    /// 一组时刻的极差：最大值减最小值，单位毫秒。差值在有符号整数里算：各实例谁先谁后不固定，无符号相减会回绕成天文数字。
    /// 相减带饱和（EvidenceArithmetic）：坏证据只会算出离谱的数，不会溢出崩溃。
    public static func spreadMilliseconds(_ values: [UInt64]) -> Double {
        guard let highest = values.max(), let lowest = values.min() else { return 0 }
        return Double(EvidenceArithmetic.difference(highest, lowest)) / 1_000_000
    }

    /// 两个时刻相差多少毫秒（绝对值）。
    public static func differenceMilliseconds(_ a: UInt64, _ b: UInt64) -> Double {
        Double(EvidenceArithmetic.difference(a, b).magnitude) / 1_000_000
    }

    /// 首个对应控制包比「统一开赛时刻 + 该切点的标称偏移」晚多少毫秒，负数是早。
    /// 时间表按秒给，秒换成纳秒只在这一步里做；三个时间先在整数里减完，最后一步才换成毫秒。
    public static func latenessMilliseconds(packetAt: UInt64, startAt: UInt64, edge: ScheduleEdge,
                                            auto: Int, transition: Int, teleop: Int) -> Double {
        let offset = edge.nominalOffset(auto: auto, transition: transition, teleop: teleop)
        let (late, overflow) = EvidenceArithmetic.difference(packetAt, startAt).subtractingReportingOverflow(offset)
        return Double(overflow ? (offset >= 0 ? .min : .max) : late) / 1_000_000
    }
}
