// DSCoreRoomBenchEvidence — 「这段时间里不该有使能包」的判定。
//
import Foundation

public enum NoEnableCheck {
    public struct Verdict: Equatable, Sendable {
        public var passed: Bool
        /// 窗口内看到的使能包个数。
        public var enabledPackets: Int
        /// 窗口内能判读的控制包个数。
        public var packets: Int
        /// 窗口内首个使能包的时刻；没有使能包时为 nil。
        public var firstEnabledPacket: UInt64?
        /// 不通过的原因，可能有几条；通过时是空的。
        public var problems: [String]
    }

    public static func verdict(_ read: ControlRecordRead, from: UInt64, to: UInt64) -> Verdict {
        let enabled = read.packets.filter(\.enabled)
        return Verdict(passed: enabled.isEmpty, enabledPackets: enabled.count, packets: read.packets.count,
                       firstEnabledPacket: enabled.first?.at, problems: enabled.isEmpty ? [] : ["出现了 \(enabled.count) 个使能包"])
    }
}
