// DSCoreRoomBenchEvidence — 一局的时间表、同步偏差与迟到量。
//
// 同步偏差与迟到量是两个量，不能混：
//   • 同步偏差只在各实例的首个对应控制包之间相减，与时间表无关。时间表整体往后挪，它不变。
//   • 迟到量是某个实例的首个对应控制包比「统一开赛时刻 + 切点的标称偏移」晚多少，与别的实例无关。全体一起晚，同步偏差是 0。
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

    /// 时间表上这个切点离统一开赛时刻多少秒。
    public func nominalOffsetSeconds(auto: Int, transition: Int, teleop: Int) -> Int {
        switch self {
        case .start: return 0
        case .transition: return auto
        case .teleop: return auto + transition
        case .end: return auto + transition + teleop
        }
    }
}

public enum SyncStatistics {
    /// 一组时刻的极差：最大值减最小值，单位毫秒。差值在有符号整数里算：各实例谁先谁后不固定，无符号相减会回绕成天文数字。
    public static func spreadMilliseconds(_ values: [UInt64]) -> Double {
        let signed = values.map { Int64(bitPattern: $0) }
        guard let highest = signed.max(), let lowest = signed.min() else { return 0 }
        return Double(highest - lowest) / 1_000_000
    }

    /// 两个时刻相差多少毫秒（绝对值）。
    public static func differenceMilliseconds(_ a: UInt64, _ b: UInt64) -> Double {
        Double(abs(Int64(bitPattern: a) - Int64(bitPattern: b))) / 1_000_000
    }

    /// 首个对应控制包比「统一开赛时刻 + 标称偏移」晚多少毫秒，负数是早。
    public static func latenessMilliseconds(packetAt: UInt64, startAt: UInt64, nominalOffsetSeconds: Int) -> Double {
        Double(Int64(bitPattern: packetAt) - Int64(bitPattern: startAt)) / 1_000_000 - Double(nominalOffsetSeconds)
    }
}
