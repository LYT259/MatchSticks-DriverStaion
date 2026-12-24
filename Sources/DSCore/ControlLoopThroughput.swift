import Foundation

// 控制环吞吐窗口计算（#433）。
//
// 吞吐分母只用控制环生成 .stats 时的单调时刻（与 TickTrace.at 同源，DispatchTime uptime 秒），
// 绝不用主线程处理事件时的墙钟 Date()：主线程停顿后集中排空 N 个积压事件时，它们的控制环时间戳
// 仍然相隔约 1s，算出的仍是控制环真实吞吐，而不是分母趋近 0 的几十万 Hz。
//
// 窗口结论分三种：
// - 正常窗口：按原格式输出速率（日志格式与历史/E2E 解析完全不变）；
// - 投递积压窗口（窗口内样本投递滞后超阈值，或一段控制环时间窗内的样本在极短接收间隔内集中排空）：
//   速率仍按控制环单调区间计算，但带 backlog=1 显式标记，不冒充无积压实时窗口；
// - 异常窗口（时间跨度非正/非有限、计数回退、跨度短于物理下限、或速率超出控制环物理上限）：
//   绝不输出数值速率，只输出 window=invalid reason=<code> 标记与原始计数；异常行不含 "<数> Hz" 片段，
//   因此 test-e2e.sh 的最低吞吐解析不会把它当成正常读数，也不会拿它兜底假绿。

public struct ControlLoopThroughputTracker: Sendable {

    public enum WindowIssue: String, Sendable {
        case nonMonotonicSpan
        case counterReset
        case spanTooShort
        case implausibleRate
    }

    public struct Report: Sendable {
        public var hz: Double?
        public var tx: UInt64
        public var rx: UInt64
        public var loss: Double
        public var backlogged: Bool
        public var issue: WindowIssue?
        public var spanSeconds: Double
        public var maxDeliveryLagSeconds: Double

        public var logLine: String {
            if let issue, hz == nil {
                return tr("控制环吞吐：异常窗口不计速率（window=invalid reason=%@ tx=%d rx=%d loss=%.1f%%）",
                          issue.rawValue, tx, rx, loss)
            }
            guard let hz else {
                return tr("控制环吞吐：异常窗口不计速率（window=invalid reason=%@ tx=%d rx=%d loss=%.1f%%）",
                          WindowIssue.nonMonotonicSpan.rawValue, tx, rx, loss)
            }
            if backlogged {
                return tr("控制环吞吐：%.1f Hz（tx=%d rx=%d loss=%.1f%%；backlog=1 含主线程积压窗口，按控制环单调时间计）",
                          hz, tx, rx, loss)
            }
            return tr("控制环吞吐：%.1f Hz（tx=%d rx=%d loss=%.1f%%）", hz, tx, rx, loss)
        }
    }

    /// 报告间隔 = 5 个统计区间（与既有「每 5s 一条」节奏一致：第 5 个样本建基线，第 10、15… 个出报告）。
    public static let reportIntervalCount = 5
    /// DSClient 相邻两次统计的发射间隔恒 > 1.0s（now - lastStatsAt > 1.0）；5 个区间正常约 5s，
    /// 留裕度取 4.0s 为下限——低于下限说明时间戳或计数序列异常，不能拿这种分母去算速率。
    public static let minPlausibleSpanSeconds = 4.0
    /// 20ms 控制周期对应 50Hz；即使计时器抖动，5 秒窗平均发射速率也不可能超过 200Hz。
    public static let maxPlausibleRateHz = 200.0
    /// 投递滞后超过 0.5s（半个统计周期）即认定窗口含积压。
    public static let backlogLagThresholdSeconds = 0.5
    /// 集中排空判定：窗口跨了 ≥4s 控制环时间，但这 5 个区间在 MainActor 侧只占不到 25% 的接收时间跨度。
    private static let burstDrainMinLoopSpan = 4.0
    private static let burstDrainReceiptRatio = 0.25

    private struct Sample {
        var tx: UInt64
        var rx: UInt64
        var loss: Double
        var at: Double
        var receivedAt: Double
    }

    private var recent: [Sample] = []
    private var totalCount = 0

    public init() {}

    public mutating func ingest(tx: UInt64, rx: UInt64, loss: Double, at: Double, receivedAt: Double) -> Report? {
        totalCount += 1
        recent.append(Sample(tx: tx, rx: rx, loss: loss, at: at, receivedAt: receivedAt))
        let needed = Self.reportIntervalCount + 1
        if recent.count > needed {
            recent.removeFirst(recent.count - needed)
        }
        guard totalCount >= 2 * Self.reportIntervalCount,
              totalCount % Self.reportIntervalCount == 0,
              recent.count == needed else { return nil }

        let baseline = recent[0]
        let current = recent[needed - 1]
        let windowSamples = Array(recent[1...])
        let lags = windowSamples.map { max(0, $0.receivedAt - $0.at) }
        let maxLag = lags.max() ?? 0
        let span = current.at - baseline.at
        let receiptSpan = current.receivedAt - baseline.receivedAt

        let lagBacklog = windowSamples.contains {
            let lag = $0.receivedAt - $0.at
            return !lag.isFinite || lag >= Self.backlogLagThresholdSeconds
        }
        let burstBacklog = span.isFinite && span >= Self.burstDrainMinLoopSpan
            && receiptSpan.isFinite && receiptSpan >= 0 && receiptSpan < span * Self.burstDrainReceiptRatio
        let backlogged = lagBacklog || burstBacklog

        var issue: WindowIssue?
        if !span.isFinite || span <= 0 || !maxLag.isFinite || !receiptSpan.isFinite {
            issue = .nonMonotonicSpan
        } else if current.tx < baseline.tx {
            issue = .counterReset
        } else if span < Self.minPlausibleSpanSeconds {
            issue = .spanTooShort
        }

        var hzValue: Double?
        if issue == nil {
            let candidate = Double(current.tx - baseline.tx) / span
            if !candidate.isFinite || candidate < 0 || candidate > Self.maxPlausibleRateHz {
                issue = .implausibleRate
            } else {
                hzValue = candidate
            }
        }

        return Report(
            hz: issue == nil ? hzValue : nil,
            tx: current.tx,
            rx: current.rx,
            loss: current.loss,
            backlogged: backlogged,
            issue: issue,
            spanSeconds: span,
            maxDeliveryLagSeconds: maxLag
        )
    }
}
