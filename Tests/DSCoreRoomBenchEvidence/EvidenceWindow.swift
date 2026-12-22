// DSCoreRoomBenchEvidence — 证据窗口的终点怎么定。
//
// 「某个时刻之后不该再有使能包」这类窗口不能无限往后延：实例会被重新武装，下一局的使能是正当的；
// 进程被结束之后记录也不再增长。终点取两道截止里早的那一个，都没有（或都晚于兜底时刻）才用到调用方给的兜底时刻。
//
// 终点落在武装时刻本身上，窗口 [起, 终] 两端都算在内（#373：原先提前 50 ms 收尾，紧挨着下一次武装的那几十毫秒成了盲区）。
// 这样是安全的：实例被武装之前不可能有正当的使能包；武装之后到统一开赛之间是倒数，期间也不使能。
// 所以终点之前不会有下一局的正当使能。终点之后到开赛之间的倒数段由 CountdownWindow 另起一段窗口盖住（#394）。

public enum EvidenceWindowEnd {
    /// 下一次武装的时刻是怎么定下来的。
    public enum Basis: Equatable, Sendable {
        /// 编排器观察到这个实例已武装的时刻（rounds.jsonl 的 tArmed）：不早于它真正被武装的那一刻。
        /// 武装之前的控制包全在窗口里。
        case observed
        /// 更早的证据没记武装时刻，退而取它参加的下一局的开赛命令时刻。命令到实际武装之间的几毫秒不在窗口里。
        case startCommand
    }

    public enum Bound: Equatable, Sendable {
        /// 两道截止都没有，或都晚于兜底时刻：到兜底时刻为止（通常是「现在」或这一局结束之后）。
        case fallback
        /// 到这个实例下一次被武装的时刻为止（含）：值是下一次武装的时刻，依据见 Basis。
        case nextArming(at: UInt64, basis: Basis)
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

        /// 终点依据的名字：止于下一次武装时是 observed 或 startCommand，别的为 nil。
        public var basisName: String? {
            switch self {
            case .nextArming(_, let basis):
                switch basis {
                case .observed: return "observed"
                case .startCommand: return "startCommand"
                }
            default: return nil
            }
        }
    }

    /// 终点不晚于三者里最早的：兜底时刻 `fallback`；这个实例下一次被武装的时刻 `nextArming`（含）；`launchEnds` 里第一个晚于 `moment` 的进程结束时刻。
    /// `nextArming` 不晚于 `moment` 的不算（那是已经过去的武装）。
    public static func resolve(after moment: UInt64, fallback: UInt64, nextArming: (at: UInt64, basis: Basis)?, launchEnds: [UInt64?]) -> (at: UInt64, bound: Bound) {
        var best = fallback
        var bound = Bound.fallback
        if let arming = nextArming, arming.at > moment, arming.at < best {
            best = arming.at
            bound = .nextArming(at: arming.at, basis: arming.basis)
        }
        if let ended = launchEnds.compactMap({ $0 }).first(where: { $0 > moment }), ended < best {
            best = ended
            bound = .launchEnd(ended)
        }
        return (best, bound)
    }

    /// 停机时延窗口（latencies.json）的终点：止于这个实例下一次被武装的时刻或它的进程结束；两道截止都没有，才往后看 `horizon` 这么久。
    /// 兜底不能抢在下一次武装前面：房主异常退出后成员要等房间丢失上限 30 秒才退出房间，下一局在那之后才武装。
    /// 兜底也取 30 秒的话，窗口会提前零点一秒收尾，兜底到下一次武装之间没人看——和 #373 提前 50 ms 收尾是同一类盲区。
    public static func latencyEnd(after moment: UInt64, horizon: UInt64, nextArming: (at: UInt64, basis: Basis)?,
                                  launchEnds: [UInt64?]) -> (at: UInt64, bound: Bound) {
        let next = nextArming.flatMap { $0.at > moment ? $0 : nil }
        return resolve(after: moment, fallback: next == nil ? moment &+ horizon : UInt64.max, nextArming: next, launchEnds: launchEnds)
    }

    /// 一局里与「下一次武装」有关的三样：开赛命令的时刻、参赛实例、观察到的各参赛实例已武装的时刻。
    public typealias RoundArming = (startedAt: UInt64, participants: [String], armed: [String: UInt64])

    /// 这个实例在 `moment` 之后下一次被武装的时刻与依据：按局的先后，找后面第一个把它列为参赛者的局。
    /// 那一局记了它的武装时刻就用它（observed）；更早的证据没记，退而用那一局的开赛命令时刻（startCommand）。没有这样的局就是 nil。
    /// 只看编排器自己的局次记录，不看实例的房间事件：房主的事件环里不记 matchArmed，按事件找房主的窗口会跨过它真正的下一次武装（#327）。
    public static func nextArming(rounds: [RoundArming], instance: String, after moment: UInt64) -> (at: UInt64, basis: Basis)? {
        for round in rounds where round.startedAt > moment && round.participants.contains(instance) {
            // 武装发生在开赛命令之后；不晚于它的读数不是观察到的武装时刻（读取时就不采信，这里再兜一层）
            if let observed = round.armed[instance], observed > round.startedAt { return (observed, .observed) }
            return (round.startedAt, .startCommand)
        }
        return nil
    }
}

/// 倒数段的零使能窗口（#394）：武装之后到统一开赛之前，参赛实例不该有使能包。
/// 窗口取 [开赛命令, 统一开赛时刻]，两端都算在内。开赛命令被接受时房间就离开了大厅，到统一开赛之前不可能有正当的使能包；
/// 统一开赛时刻不早于真正的开赛，所以开赛后的正当使能包（实测最早在它之后 7 ms）不会落进来。
/// 武装时刻不当起点：编排器观察到它已武装比它真正被武装晚零点几到几毫秒，那一段同样是武装之后，一并盖进来。
public enum CountdownWindow {
    /// 要有这个实例在这一局的武装时刻（证明它确实参加了这一局的武装）和这一局的统一开赛时刻；缺哪个都定不出窗口，返回 nil，由调用方记未验证。
    /// 读取时已经核对过的先后关系这里再兜一层：武装在开赛命令之后、统一开赛之前。
    public static func bounds(command: UInt64, armed: UInt64?, startAt: UInt64?) -> (from: UInt64, to: UInt64)? {
        guard let armed, let startAt, armed > command, startAt > armed else { return nil }
        return (command, startAt)
    }
}

/// 停机时延窗口（事件之后不该再有使能包）的起点：使能包从哪里开始数。
public enum LatencyStart {
    /// 事件时刻 `at` 是哪个时点，决定了从哪里数起。
    public enum After: String, Equatable, Sendable {
        /// 命令类事件：`at` 是实例处理完这条命令的那一刻（状态回复里的 tDone）。处理完之后不该再发出使能包，从 `at` 数起。
        /// 实例处理命令时同步发出的那个失能包，时间戳比 tDone 早一点，按「事件之后的首个失能包」去找会落到下一个控制包上，
        /// 中间这最长 20 ms 就没人看。
        case handled
        /// 外部计时的事件（中继切断、链路哑掉、房主被杀或退出）：`at` 是编排器动手的那一刻，实例要到失能时才知道出了事，
        /// 这之前照常发出的使能包是正当的。从事件之后的首个失能包数起。
        case firstDisabled
    }

    /// 使能包从这个时刻起数（含）。`.firstDisabled` 而事件之后没有失能包时是 nil，那种情况由调用方另判「一直没失能」。
    public static func countFrom(after: After, at: UInt64, firstDisabled: UInt64?) -> UInt64? {
        switch after {
        case .handled: return at
        case .firstDisabled: return firstDisabled
        }
    }
}
