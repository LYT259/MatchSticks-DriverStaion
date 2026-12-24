import Foundation
import DSCore

// 控制环吞吐窗口计算（#433）：单调时钟窗口、主线程积压标记、异常窗口绝不输出虚假数值速率。
// 纯内存计算，不占端口，可在 macOS / Linux / Windows 三端运行。

func controlLoopThroughputNormalCadenceTests() {
    var tracker = ControlLoopThroughputTracker()
    var reports: [ControlLoopThroughputTracker.Report] = []
    for i in 0..<25 {
        let at = 1_000.0 + Double(i) * 1.01
        if let r = tracker.ingest(tx: UInt64(10_000 + i * 50), rx: UInt64(9_990 + i * 50), loss: 0.2,
                                  at: at, receivedAt: at + 0.003) {
            reports.append(r)
        }
    }
    check(reports.count == 4, "前 25 个统计样本在第 10/15/20/25 个各出一条报告，实得 \(reports.count)")
    check(reports.allSatisfy { !($0.backlogged) && $0.issue == nil }, "正常节拍窗口无积压、无异常标记")
    check(reports.allSatisfy { abs(($0.hz ?? 0) - 49.50495) < 0.05 }, "正常窗口速率按控制环单调跨度计算约 49.5Hz")
    check(reports.first?.logLine.contains("backlog=1") == false && reports.first?.logLine.contains("window=invalid") == false,
          "正常窗口日志不附带 backlog / invalid 标记：\(reports.first?.logLine ?? "")")

    let savedMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(savedMode) }
    LanguageManager.shared.setMode(.chinese)
    let zh = reports[0].logLine
    check(zh.hasPrefix("控制环吞吐：49.5 Hz（tx=") && zh.contains("rx=") && zh.contains("loss=0.2%"),
          "中文正常格式与既有格式一致：\(zh)")
    LanguageManager.shared.setMode(.english)
    let en = reports[0].logLine
    check(en.hasPrefix("Control loop throughput: 49.5 Hz (tx=") && en.contains(" rx=") && en.contains(" loss=0.2%)"),
          "英文正常格式翻译正确：\(en)")
}

func controlLoopThroughputBacklogTests() {
    // #433 原场景：控制环持续 50Hz 跑，主线程冻结 ~12s 期间产出的 12 个统计全部积压，
    // 解冻后这 12 个事件在 ~5ms 内被 MainActor 集中消费完。
    var tracker = ControlLoopThroughputTracker()
    let loopBase = 5_000.0
    let mainThawMono = loopBase + 12.0  // 第 12 个统计（at=base+11.11）生成后不久解冻恢复处理，之后恢复实时投递
    var reports: [ControlLoopThroughputTracker.Report] = []
    for i in 0..<40 {
        let at = loopBase + Double(i) * 1.01
        let receivedAt: Double
        if i < 12 {
            receivedAt = mainThawMono + Double(i) * 0.0004  // 解冻后 5ms 内排空这 12 个
        } else {
            receivedAt = at + 0.002  // 恢复实时投递
        }
        if let r = tracker.ingest(tx: UInt64(20_000 + i * 50), rx: UInt64(20_000 + i * 50), loss: 0.0,
                                  at: at, receivedAt: receivedAt) {
            reports.append(r)
        }
    }
    check(reports.count == 7, "40 个样本产出 7 条报告（10/15/20/25/30/35/40 个处），实得 \(reports.count)")
    check(reports.allSatisfy { $0.issue == nil && ($0.hz ?? 0) > 40 && ($0.hz ?? 0) < 60 },
          "主线程冻结 + 积压排空后吞吐仍反映控制环真实 ~49.5Hz，绝不出现 119410/214633 之类超高值：\(reports.map { $0.hz ?? -1 })")
    // 前两个报告（第 5→10、第 10→15 个区间）落在积压排空段内，必须显式带 backlog=1 标记
    check(reports.prefix(2).allSatisfy { $0.backlogged && $0.logLine.contains("backlog=1") },
          "积压排空段报告带显式 backlog=1 标记：\(reports.prefix(2).map { $0.logLine })")
    check(reports.dropFirst(2).allSatisfy { !$0.backlogged },
          "投递恢复实时后后续窗口不再误标 backlog：\(reports.dropFirst(2).map { $0.logLine })")

    // 直接验证 test-e2e.sh 的 sed 解析规则在三种语言/形态行上的行为：
    // 正常行与 backlog 行都能抽出数值 Hz，invalid 行抽不出数值 Hz（不会污染最低吞吐，也不会被当成正常高值）。
    let savedMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(savedMode) }
    for mode in [LanguageMode.chinese, LanguageMode.english] {
        LanguageManager.shared.setMode(mode)
        let backlogLine = reports[0].logLine
        check(backlogLine.contains("backlog=1"), "积压标记在 \(mode.rawValue) 下均含稳定标识")
        if let hz = parseThroughputHzForE2E(backlogLine) {
            check(hz > 40 && hz < 60, "E2E 解析规则可读出积压行的真实 Hz：\(backlogLine)")
        } else {
            check(false, "E2E 解析规则未能读出积压行 Hz：\(backlogLine)")
        }
    }

    // 投递延迟单点超阈值也足以标记积压（不必整段集中排空）
    var lagTracker = ControlLoopThroughputTracker()
    var lastReport: ControlLoopThroughputTracker.Report?
    for i in 0..<10 {
        let at = 100.0 + Double(i) * 1.01
        let received = (i == 8) ? at + 0.8 : at + 0.005
        if let r = lagTracker.ingest(tx: UInt64(i * 50), rx: UInt64(i * 50), loss: 0, at: at, receivedAt: received) {
            lastReport = r
        }
    }
    check(lastReport?.backlogged == true && lastReport?.issue == nil, "窗口内单样本投递滞后 ≥0.5s 也标记 backlog")
}

func controlLoopThroughputAnomalyTests() {
    let savedMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(savedMode) }
    LanguageManager.shared.setMode(.chinese)

    // ① 时间戳倒退 / 停滞：分母非正 → window=invalid 且不输出数值 Hz
    do {
        var t = ControlLoopThroughputTracker()
        var last: ControlLoopThroughputTracker.Report?
        for i in 0..<10 {
            if let r = t.ingest(tx: UInt64(i * 50), rx: UInt64(i * 50), loss: 0, at: 100.0, receivedAt: 100.0 + Double(i)) {
                last = r
            }
        }
        check(last?.issue == .nonMonotonicSpan && last?.hz == nil, "时间戳不前进判 nonMonotonicSpan 且不输出 Hz")
        check(last?.logLine.contains("window=invalid") == true && last?.logLine.contains("Hz") == false,
              "时间戳异常日志含 window=invalid 且不含 Hz 数值片段：\(last?.logLine ?? "")")
    }

    // ② 计数器回退（客户端重建导致 txCount 归零）→ counterReset，不用 UInt64 下溢算天文数字
    do {
        var t = ControlLoopThroughputTracker()
        var last: ControlLoopThroughputTracker.Report?
        for i in 0..<10 {
            let tx: UInt64 = i < 5 ? UInt64(50_000 + i * 50) : UInt64(i * 50)
            if let r = t.ingest(tx: tx, rx: tx, loss: 0, at: 100.0 + Double(i) * 1.01, receivedAt: 100.0 + Double(i) * 1.01) {
                last = r
            }
        }
        check(last?.issue == .counterReset && last?.hz == nil, "计数回退判 counterReset 且不输出 Hz：\(String(describing: last))")
        check(last?.logLine.contains("Hz") == false, "计数回退行不含 Hz 片段：\(last?.logLine ?? "")")
    }

    // ③ 5 个区间跨度 < 4s（分母异常小）→ spanTooShort，即使 tx 差很小也不打印膨胀速率
    do {
        var t = ControlLoopThroughputTracker()
        var last: ControlLoopThroughputTracker.Report?
        for i in 0..<10 {
            let at = 100.0 + Double(i) * 0.5
            if let r = t.ingest(tx: UInt64(i * 10), rx: UInt64(i * 10), loss: 0, at: at, receivedAt: at) {
                last = r
            }
        }
        check(last?.issue == .spanTooShort && last?.hz == nil, "窗口跨度过小判 spanTooShort 且不输出 Hz")
    }

    // ④ 时间戳单调且跨度正常，但 tx 增量折算速率超出控制环物理上限 → implausibleRate 不打印超高值
    do {
        var t = ControlLoopThroughputTracker()
        var last: ControlLoopThroughputTracker.Report?
        for i in 0..<10 {
            let at = 100.0 + Double(i) * 1.01
            if let r = t.ingest(tx: UInt64(i * 2_000), rx: UInt64(i * 50), loss: 0, at: at, receivedAt: at) {
                last = r
            }
        }
        check(last?.issue == .implausibleRate && last?.hz == nil, "物理不可能高值判 implausibleRate 且不输出 Hz")
    }

    // ⑤ 英文模式下 invalid 行同样无 "Hz" 片段，E2E 解析抽不出数值
    LanguageManager.shared.setMode(.english)
    var t = ControlLoopThroughputTracker()
    var line = ""
    for i in 0..<10 {
        if let r = t.ingest(tx: 100, rx: 100, loss: 0, at: 50.0, receivedAt: 50.0 + Double(i)) {
            line = r.logLine
        }
    }
    check(line.contains("window=invalid") && line.contains("throughput: ") == true && parseThroughputHzForE2E(line) == nil,
          "英文异常行 E2E 解析抽不出数值 Hz：\(line)")

    // ⑥ 长跑 10,000 样本滑窗仍稳定精确
    var longRun = ControlLoopThroughputTracker()
    var longReports = 0
    for i in 0..<10_000 {
        let at = 10_000.0 + Double(i) * 1.01
        if let r = longRun.ingest(tx: UInt64(i * 50), rx: UInt64(i * 50), loss: 0, at: at, receivedAt: at + 0.001) {
            longReports += 1
            if i == 9_999 {
                check(abs((r.hz ?? 0) - 49.50495) < 0.05 && !r.backlogged, "长跑末段报告仍准确且无假积压")
            }
        }
    }
    check(longReports == 1_999, "长跑 10,000 样本报告数 = (10000-10)/5 + 1 = 1999，实得 \(longReports)")
}

/// 与 scripts/test-e2e.sh 的 sed 规则等价：`.*(吞吐：|throughput: )([0-9.]+) Hz.*`（贪婪前缀，行内无第二处吞吐标记时即直接紧随）。
private func parseThroughputHzForE2E(_ line: String) -> Double? {
    // sed 中 .* 贪婪 → 从最后一个能匹配的 (吞吐：|throughput: ) 起取紧邻的 [0-9.]+ Hz
    var best: Double?
    for marker in ["吞吐：", "throughput: "] {
        var searchStart = line.startIndex
        while let r = line.range(of: marker, range: searchStart..<line.endIndex) {
            let rest = line[r.upperBound...]
            var digits = ""
            for ch in rest {
                if ch.isNumber || ch == "." { digits.append(ch) } else { break }
            }
            let afterDigits = rest.dropFirst(digits.count)
            if !digits.isEmpty, afterDigits.hasPrefix(" Hz"), let value = Double(digits) {
                best = value
            }
            searchStart = r.upperBound
        }
    }
    return best
}

func runAllControlLoopThroughputTests() {
    runTest("controlLoopThroughputNormalCadence", controlLoopThroughputNormalCadenceTests)
    runTest("controlLoopThroughputBacklog433", controlLoopThroughputBacklogTests)
    runTest("controlLoopThroughputAnomaly433", controlLoopThroughputAnomalyTests)
}
