// DSCoreRoomBenchEvidence — 证据窗口的终点怎么定。
//
// 「某个时刻之后不该再有使能包」这类窗口不能无限往后延：实例会被重新武装，下一局的使能是正当的；
// 进程被结束之后记录也不再增长。终点取两道截止里早的那一个，都没有（或都晚于兜底时刻）才用到调用方给的兜底时刻。

public enum EvidenceWindowEnd {
    /// 窗口终点落在这个实例下一次被武装之前多少纳秒。武装紧随开赛命令，留出这点余量。
    public static let armingMargin: UInt64 = 50_000_000

    public enum Bound: Equatable, Sendable {
        /// 两道截止都没有，或都晚于兜底时刻：到兜底时刻为止（通常是「现在」或这一局结束之后）。
        case fallback
        /// 这个实例下一次被武装之前（值是下一次武装的时刻）。
        case nextArming(UInt64)
        /// 这个实例的进程结束（值是编排器发出退出命令或 kill 的时刻）。
        case launchEnd(UInt64)

        /// 写进证据文件时用的名字。
        public var name: String {
            switch self {
            case .fallback: return "fallback"
            case .nextArming: return "nextArming"
            case .launchEnd: return "launchEnd"
            }
        }
    }

    /// 终点不晚于三者里最早的：兜底时刻 `fallback`；`nextArming` 之前 50 ms；`launchEnds` 里第一个晚于 `moment` 的进程结束时刻。
    /// `nextArming` 不晚于 `moment` 的不算（那是已经过去的武装）。
    public static func resolve(after moment: UInt64, fallback: UInt64, nextArming: UInt64?, launchEnds: [UInt64?]) -> (at: UInt64, bound: Bound) {
        var best = fallback
        var bound = Bound.fallback
        if let arming = nextArming, arming > moment {
            let limit = arming > armingMargin ? arming - armingMargin : 0
            if limit < best {
                best = limit
                bound = .nextArming(arming)
            }
        }
        if let ended = launchEnds.compactMap({ $0 }).first(where: { $0 > moment }), ended < best {
            best = ended
            bound = .launchEnd(ended)
        }
        return (best, bound)
    }
}
