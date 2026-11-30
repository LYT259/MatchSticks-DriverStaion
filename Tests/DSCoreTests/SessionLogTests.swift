// MARK: 使能诊断记录（SessionLog / SessionRecorder / SessionLogMaintenance；ADR-0011）
//
// 三层证据：
// - 纯函数：tick 编码往返、JSON 转义与定点数、行键序；
// - 记录器状态机（注入时钟 + 手动推进，autoTimer=false）：预卷 / 使能 / 尾段 / 重连计时 /
//   失能原因 / 尾段中再次使能 / 退出收尾 / 缓冲溢出 / 目录维护；
// - 真实控制环：DSClient 只读探针 + 记录器端到端（断联 → 自动失能 → 重连），
//   同时断言探针挂上后既有安全行为不变。

import Foundation
import DSCore

private final class SessionTestClock {
    var wall = Date(timeIntervalSince1970: 1_764_000_000)
    var mono = 100.0
}

private final class SessionOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(SessionEndReason, SessionSummary)] = []
    var values: [(SessionEndReason, SessionSummary)] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
    var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return items.isEmpty
    }
    func record(_ reason: SessionEndReason, _ summary: SessionSummary) {
        lock.lock(); items.append((reason, summary)); lock.unlock()
    }
}

private func sessionTestDirectory(_ label: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-driver-staion-sessionlog-\(label)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func sessionTestFiles(_ directory: URL) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
        .filter { url in
            url.pathExtension == SessionLogFormat.fileExtension
                && (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeRegular
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
}

private func sessionTestFile(endingWith reason: SessionEndReason, in directory: URL) -> (URL, [[String: Any]])? {
    sessionTestFiles(directory).map { ($0, sessionTestLines($0)) }
        .first { $0.1.last?["reason"] as? String == reason.rawValue }
}

private func sessionTestLines(_ url: URL) -> [[String: Any]] {
    SessionLogReader.lines(in: (try? Data(contentsOf: url)) ?? Data())
}

private func sessionTestText(_ url: URL) -> String? {
    try? String(contentsOf: url, encoding: .utf8)
}

private func sessionTestManifest() -> SessionManifest {
    var manifest = SessionManifest()
    manifest.appVersion = "0.1.0-test"
    manifest.build = "7"
    manifest.protocolKind = "ni"
    manifest.simulator = true
    manifest.teamNumber = 254
    manifest.candidates = ["127.0.0.1"]
    manifest.connectedHost = "127.0.0.1"
    manifest.mode = "teleoperated"
    manifest.alliance = "red1"
    return manifest
}

/// 从 start 起每 step 一拍，喂完把测试时钟拨到最后一拍（与真实世界一致：事件总发生在已经过去的 tick 之后）；
/// 返回最后一拍的时刻
@discardableResult
private func feedTicks(_ recorder: SessionRecorder, _ clock: SessionTestClock, from start: Double, count: Int,
                       step: Double = 0.02, sent: Bool = true, connected: Bool = true, responses: Int? = nil,
                       target: String = "127.0.0.1") -> Double {
    var at = start
    for _ in 0..<count {
        at += step
        recorder.noteTick(DSClient.TickTrace(sent: sent, responses: responses ?? (connected ? 1 : 0),
                                             connected: connected, target: target, at: at))
    }
    clock.wall = clock.wall.addingTimeInterval(at - start)
    clock.mono = at
    return at
}

private func int(_ line: [String: Any], _ key: String) -> Int? {
    (line[key] as? NSNumber)?.intValue
}

private func number(_ line: [String: Any], _ key: String) -> Double? {
    (line[key] as? NSNumber)?.doubleValue
}

private func summary(_ endLine: [String: Any]) -> [String: Any] {
    (endLine["summary"] as? [String: Any]) ?? [:]
}

private func types(_ lines: [[String: Any]]) -> [String] {
    lines.compactMap { $0["type"] as? String }
}

private func marks(_ lines: [[String: Any]]) -> [String] {
    lines.filter { $0["type"] as? String == "mark" }.compactMap { $0["kind"] as? String }
}

/// ticks 行的游程：[tick 数, 编码, 起始 t]
private func runs(_ lines: [[String: Any]]) -> [(count: Int, code: Int, start: Double)] {
    lines.filter { $0["type"] as? String == "ticks" }.flatMap { line in
        ((line["runs"] as? [Any]) ?? []).compactMap { raw in
            guard let run = raw as? [Any], run.count == 3,
                  let count = (run[0] as? NSNumber)?.intValue,
                  let code = (run[1] as? NSNumber)?.intValue,
                  let start = (run[2] as? NSNumber)?.doubleValue else { return nil }
            return (count, code, start)
        }
    }
}

private func testRecorder(_ clock: SessionTestClock) -> SessionRecorder {
    SessionRecorder(autoTimer: false, wallClock: { clock.wall }, monoClock: { clock.mono },
                    redactions: ["/Users/example"])
}

// MARK: 纯函数

func sessionTickCodeTests() {
    for sent in [false, true] {
        for connected in [false, true] {
            for responses in 0...5 {
                for target in [0, 3, 15, 40] {
                    let code = SessionTickCode.make(sent: sent, connected: connected, responses: responses, targetID: target)
                    check(SessionTickCode.sent(code) == sent, "tick 编码 sent 往返")
                    check(SessionTickCode.connected(code) == connected, "tick 编码 connected 往返")
                    check(SessionTickCode.responses(code) == min(responses, 3), "tick 编码 responses 封顶 3")
                    check(SessionTickCode.targetID(code) == min(target, 15), "tick 编码 target 封顶 15")
                    check((0...255).contains(code), "tick 编码落在 1 字节内")
                }
            }
        }
    }
    // 负数输入不崩、不出负数位
    let code = SessionTickCode.make(sent: false, connected: false, responses: -4, targetID: -2)
    check(SessionTickCode.responses(code) == 0 && SessionTickCode.targetID(code) == 0, "tick 编码负输入夹到 0")
}

func sessionJSONTextTests() {
    let tricky = "引号\" 反斜杠\\ 换行\n 回车\r 制表\t 退格\u{08} 换页\u{0C} 控制\u{01} 中文 表情 😀"
    let roundTrip = ((try? JSONSerialization.jsonObject(with: Data(("[" + JSONText.escaped(tricky) + "]").utf8)))
        as? [Any])?.first as? String
    check(roundTrip == tricky, "JSON 转义往返")

    check(JSONText.fixed(0.125, decimals: 3) == "0.125", "定点 3 位小数")
    check(JSONText.fixed(-0.0001, decimals: 3) == "0.000", "-0 归 0")
    check(JSONText.fixed(12.25, decimals: 2) == "12.25", "定点 2 位小数")
    check(JSONText.fixed(-3.5, decimals: 0) == "-4", "定点 0 位小数取整并保留负号")
    check(JSONText.fixed(0.5, decimals: 0) == "1", "定点 0 位小数四舍五入")
    check(JSONText.fixed(.nan, decimals: 2) == "null" && JSONText.fixed(.infinity, decimals: 2) == "null",
          "非有限值输出 null")

    var line = JSONLine()
    line.string("type", "sample")
    line.int("tx", 250)
    line.double("loss", 3.25, decimals: 1)
    line.bool("ok", true)
    line.strings("candidates", ["10.2.54.2", "172.22.11.2"])
    line.raw("runs", "[[50,3,0.000]]")
    line.double("missing", 0, decimals: 1, isNil: true)
    check(line.line == #"{"type":"sample","tx":250,"loss":3.3,"ok":true,"candidates":["10.2.54.2","172.22.11.2"],"runs":[[50,3,0.000]],"missing":null}"#,
          "行键序与取值固定（得到 \(line.line)）")

    // 采样行：nil 字段写 null，计数夹在 Int 范围内
    let sample = SessionSample(lossPercent: 100, txCount: UInt64.max, rxCount: 3, batteryVolts: 12.254)
    let sampleLine = sample.line(t: 0, dsEnabled: true, connected: false)
    check(sampleLine.contains(#""rioCPU":null"#) && sampleLine.contains(#""can":null"#), "采样行 nil 字段写 null")
    check(sampleLine.contains(#""tx":9223372036854775807"#) && sampleLine.contains(#""battery":12.25"#),
          "采样行计数夹取与电压两位小数")
}

// MARK: 记录器状态机

func sessionRecorderLifecycleTests() {
    let directory = sessionTestDirectory("lifecycle")
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = SessionTestClock()
    let recorder = testRecorder(clock)
    let outcome = SessionOutcome()
    recorder.onFinish = { _, reason, summary in outcome.record(reason, summary) }
    recorder.start(directory: directory)
    recorder.flush()
    check(sessionTestFiles(directory).isEmpty, "启动只建目录，不建文件")

    // 未使能：tick 与事件只进预卷缓冲；链路在 T0 建立
    feedTicks(recorder, clock, from: clock.mono, count: 150) // 3 秒，到 103.0
    recorder.noteLink(connected: true, host: "127.0.0.1")
    recorder.noteEvent("link established with 127.0.0.1")
    recorder.noteEvent("打开 /Users/example/Library/Logs/a.dslog")
    recorder.noteSample(SessionSample(lossPercent: 9, txCount: 10, rxCount: 9, batteryVolts: 12), dsEnabled: false)
    recorder.flush()
    recorder.pump()
    check(sessionTestFiles(directory).isEmpty, "未使能不建文件（pump 之后）")

    // 20 毫秒后按下使能
    clock.mono = 103.02
    clock.wall = clock.wall.addingTimeInterval(0.02)
    recorder.begin(manifest: sessionTestManifest())
    recorder.flush()
    recorder.pump()
    let files = sessionTestFiles(directory)
    check(files.count == 1, "按下使能建一份文件（得到 \(files.count)）")
    guard let url = files.first else { return }

    // 使能 5 秒：每拍发出并收到 1 个应答
    feedTicks(recorder, clock, from: clock.mono, count: 250)
    recorder.noteMark(.estop, detail: "Space")
    recorder.noteEvent("ENABLED（Teleoperated）")
    recorder.noteSample(SessionSample(lossPercent: 4, txCount: 250, rxCount: 240, batteryVolts: 12.2,
                                      rioCPUPercent: 30, canUtilizationPercent: 12, macCPUPercent: 18,
                                      robotWatchdogNotFed: true, brownout: true, radioReachable: true,
                                      hasRobotCode: true), dsEnabled: true)
    recorder.end(reason: .operatorDisable) // feedTicks 已把时钟拨到 108.0
    recorder.flush()
    recorder.pump()
    check(SessionLogReader.hasEndLine((try? Data(contentsOf: url)) ?? Data()) == false, "尾段未到期前不写 end 行")

    // 尾段：链路仍在 → 3 秒后收尾
    feedTicks(recorder, clock, from: clock.mono, count: 150) // 到 111.0
    clock.mono = 111.5
    clock.wall = clock.wall.addingTimeInterval(0.5)
    recorder.pump()
    recorder.flush()

    let text = sessionTestText(url) ?? ""
    check(text.hasPrefix(#"{"type":"begin","format":1,"id":"#), "首行 begin，键序固定")
    let lines = SessionLogReader.lines(in: Data(text.utf8))
    let kinds = types(lines)
    check(kinds.first == "begin" && kinds.last == "end", "begin 开头、end 收尾（\(kinds.first)…\(kinds.last)）")
    check(lines.allSatisfy { !$0.isEmpty }, "每一行都能解析成 JSON 对象")
    check(kinds.filter { $0 == "end" }.count == 1, "只写一次 end")
    check(kinds == ["begin", "event", "event", "sample", "target", "ticks", "ticks", "mark", "event", "sample",
                    "disabled", "ticks", "end"],
          "行序 = 时间序：预卷在前，disabled 之后只有尾段的 tick（\(kinds)）")

    let begin = lines[0]
    check(int(begin, "team") == 254 && (begin["simulator"] as? NSNumber)?.boolValue == true, "begin 带队伍号并标明模拟器")
    check(int(begin, "connectedBeforeMs") == 20,
          "begin 记下使能前已连接多久（\(String(describing: int(begin, "connectedBeforeMs")))）")
    check(int(begin, "startedAt") == 1_764_000_003_020, "begin 的墙钟起点（Unix 毫秒，得到 \(String(describing: int(begin, "startedAt")))）")
    check((begin["id"] as? String)?.isEmpty == false, "begin 带唯一 id")

    let targets = lines.filter { $0["type"] as? String == "target" }
    check(targets.count == 1 && targets.first?["address"] as? String == "127.0.0.1" && int(targets[0], "id") == 0,
          "目标编号表")

    let preRollEvents = lines.filter { $0["type"] as? String == "event" && (number($0, "t") ?? 0) < 0 }
    check(preRollEvents.contains { ($0["text"] as? String)?.contains("link established") == true },
          "连上机器人之后的事件进了预卷")
    check(preRollEvents.contains { ($0["text"] as? String) == "打开 ~/Library/Logs/a.dslog" }, "个人路径替换成 ~")
    check(text.contains("/Users/example") == false, "全文不残留个人路径前缀")

    let allRuns = runs(lines)
    let preRollTicks = allRuns.filter { $0.start < 0 }
    check(preRollTicks.reduce(0) { $0 + $1.count } == 150 && preRollTicks.allSatisfy { SessionTickCode.connected($0.code) },
          "预卷带使能前 3 秒的全部 tick（\(preRollTicks.reduce(0) { $0 + $1.count }) 拍）")
    let enabledRuns = allRuns.filter { $0.start >= 0 && $0.start < 5 }
    check(enabledRuns.reduce(0) { $0 + $1.count } == 250, "使能期间 250 拍（\(enabledRuns.reduce(0) { $0 + $1.count })）")
    let tailRuns = allRuns.filter { $0.start >= 5 }
    check(tailRuns.reduce(0) { $0 + $1.count } == 150, "尾段 150 拍（\(tailRuns.reduce(0) { $0 + $1.count })）")

    let preRollSample = lines.first { $0["type"] as? String == "sample" && (number($0, "t") ?? 0) < 0 } ?? [:]
    check(abs((number(preRollSample, "loss") ?? -1) - 9) < 0.001, "预卷带使能前最后一分钟采样")
    let enabledSample = lines.first { $0["type"] as? String == "sample" && (number($0, "t") ?? -1) >= 0 } ?? [:]
    check(int(enabledSample, "tx") == 250 && int(enabledSample, "rx") == 240, "使能期间的采样行")
    check((enabledSample["dsEnabled"] as? NSNumber)?.boolValue == true
            && (enabledSample["brownout"] as? NSNumber)?.boolValue == true
            && (enabledSample["watchdogNotFed"] as? NSNumber)?.boolValue == true
            && abs((number(enabledSample, "rioCPU") ?? 0) - 30) < 0.001, "采样行字段")
    check(marks(lines) == ["estop"], "类型化标记 estop")
    check(lines.contains { $0["type"] as? String == "event" && ($0["text"] as? String)?.hasPrefix("ENABLED") == true },
          "使能事件")

    let disabled = lines.first { $0["type"] as? String == "disabled" } ?? [:]
    check(disabled["reason"] as? String == SessionEndReason.operatorDisable.rawValue, "disabled 行记原因")
    let end = lines.last ?? [:]
    check(end["reason"] as? String == SessionEndReason.operatorDisable.rawValue, "end 行原因 = 操作员失能")
    let summary = summary(end)
    check(int(summary, "enabledMs") == 5000, "使能时长 5000ms（\(String(describing: int(summary, "enabledMs")))）")
    check(int(summary, "enabledTicks") == 250 && int(summary, "enabledResponses") == 250,
          "使能期间 tick 与应答计数")
    check(int(summary, "sendFailures") == 0 && int(summary, "tickGaps") == 0, "节拍正常时无发送失败、无 gap")
    check(int(summary, "linkLostWhileEnabled") == 0 && int(summary, "firstLinkLostAtMs") == -1, "使能期间未断链")
    check(int(summary, "highLossSeconds") == 0 && abs((number(summary, "maxLossPercent") ?? 0) - 4) < 0.001,
          "最大丢包来自采样")
    check(int(summary, "robotWatchdogNotFedSeconds") == 1 && int(summary, "brownoutSeconds") == 1,
          "机器人侧异常采样秒数")
    check(int(summary, "reconnectMs") == -1 && (summary["uncleanExit"] as? NSNumber)?.boolValue == false,
          "链路没断时 reconnectMs 不适用")
    check(int(end, "enabledEndedAt") == 1_764_000_008_020, "end 行记下失能瞬间（Unix 毫秒，得到 \(String(describing: int(end, "enabledEndedAt")))）")
    check(outcome.values.count == 1 && outcome.values.first?.0 == .operatorDisable, "onFinish 回调一次")

    // 收尾之后 tick 只进预卷，不再写这份文件
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    feedTicks(recorder, clock, from: clock.mono, count: 10)
    recorder.pump()
    recorder.flush()
    let sizeAfter = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    check(size == sizeAfter, "收尾后文件不再增长")
    check(outcome.values.count == 1, "收尾后不再重复回调")
}

func sessionRecorderLinkLossTests() {
    let directory = sessionTestDirectory("link-loss")
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = SessionTestClock()
    let recorder = testRecorder(clock)
    let outcome = SessionOutcome()
    recorder.onFinish = { _, reason, summary in outcome.record(reason, summary) }
    recorder.start(directory: directory)
    recorder.flush()

    // A：使能中断链 → 自动失能 → 4.5 秒后重连 → 再记 3 秒收尾
    clock.mono = 200.0
    recorder.noteLink(connected: true, host: "10.2.54.2")
    recorder.begin(manifest: sessionTestManifest())
    feedTicks(recorder, clock, from: 200.0, count: 50, target: "10.2.54.2")                   // 到 201.0，已连接
    recorder.noteLink(connected: false)
    feedTicks(recorder, clock, from: 201.0, count: 25, connected: false, target: "172.22.11.2") // 到 201.5，搜索中
    clock.mono = 201.51 // 最后一拍 201.50 之后、下一批第一拍 201.52 之前：边界不含糊
    recorder.end(reason: .autoDisable, detail: "communication lost (> 1250ms silence)")
    feedTicks(recorder, clock, from: 201.5, count: 225, connected: false, target: "172.22.11.2") // 到 206.0
    clock.mono = 206.0
    recorder.noteLink(connected: true, host: "10.2.54.2")
    feedTicks(recorder, clock, from: 206.0, count: 150, target: "10.2.54.2")                   // 到 209.0
    clock.mono = 209.2
    clock.wall = clock.wall.addingTimeInterval(0.2)
    recorder.pump()
    recorder.flush()
    check(outcome.values.count == 1, "重连后尾段自行收尾（\(outcome.values.count) 次）")
    let first = outcome.values.first ?? (.operatorDisable, SessionSummary())
    check(first.0 == .autoDisable, "结束原因 = 自动失能")
    check(first.1.linkLostWhileEnabled == 1, "使能期间断链计 1 次（\(first.1.linkLostWhileEnabled)）")
    check(first.1.firstLinkLostAtMS == 1020, "首次断链在使能后 1020ms（\(first.1.firstLinkLostAtMS)）")
    check(first.1.reconnectMS == 4490, "重连耗时 4490ms（\(first.1.reconnectMS)）")
    check(first.1.enabledTicks == 75 && first.1.enabledResponses == 50,
          "使能期间 75 拍、其中 50 拍有应答（\(first.1.enabledTicks) / \(first.1.enabledResponses)）")
    check(first.1.enabledMS == 1510, "使能时长 1510ms（\(first.1.enabledMS)）")
    check(first.1.tickGaps == 0, "时间上连续的 tick 不因阶段切换被误判为 gap")

    guard let urlA = sessionTestFiles(directory).first else { check(false, "A 文件存在"); return }
    let linesA = sessionTestLines(urlA)
    check(marks(linesA) == ["linkDown", "linkUp"], "链路标记序列（\(marks(linesA))）")
    let disabledA = linesA.first { $0["type"] as? String == "disabled" } ?? [:]
    check(disabledA["reason"] as? String == "autoDisable"
            && (disabledA["detail"] as? String)?.hasPrefix("communication lost") == true, "disabled 行带原因与细节")
    let targetLines = linesA.filter { $0["type"] as? String == "target" }
    check(targetLines.count == 2 && targetLines.last?["address"] as? String == "172.22.11.2",
          "尾段轮换到新目标时追加 target 行")
    let enabledCodes = runs(linesA).filter { $0.start >= 0 && $0.start < 1.5 }.map(\.code)
    check(enabledCodes.allSatisfy { SessionTickCode.sent($0) } && enabledCodes.contains { !SessionTickCode.connected($0) },
          "使能期间的 tick：包照发、连接标志由 1 变 0")
    check(types(linesA).last == "end", "A 文件以 end 行收尾")

    // B：断链后尾段内一直没重连 → 30 秒上限到了才收尾，reconnectMs = -1
    clock.mono = 300.0
    recorder.noteLink(connected: true, host: "10.2.54.2")
    recorder.begin(manifest: sessionTestManifest())
    feedTicks(recorder, clock, from: 300.0, count: 50)
    recorder.noteLink(connected: false)
    feedTicks(recorder, clock, from: 301.0, count: 25, connected: false)
    clock.mono = 301.5
    recorder.end(reason: .autoDisable, detail: "communication lost")
    feedTicks(recorder, clock, from: 301.5, count: 1425, connected: false) // 到 330.0
    clock.mono = 330.7
    recorder.pump()
    recorder.flush()
    check(outcome.values.count == 1, "未到 30 秒上限不收尾")
    clock.mono = 331.6
    recorder.pump()
    recorder.flush()
    check(outcome.values.count == 2, "到上限自行收尾（\(outcome.values.count) 次）")
    check(outcome.values.last?.1.reconnectMS == -1, "尾段内未重连：reconnectMs = -1")
    check(sessionTestFiles(directory).count == 2, "两次使能两份文件")

    // C：链路已断时失能，尾段未到期就退出应用 → 保留原结束原因立即收尾
    clock.mono = 400.0
    recorder.begin(manifest: sessionTestManifest())
    feedTicks(recorder, clock, from: 400.0, count: 50, connected: false)
    clock.mono = 401.0
    recorder.end(reason: .operatorDisable)
    feedTicks(recorder, clock, from: 401.0, count: 50, connected: false)
    clock.mono = 402.0
    recorder.pump()
    recorder.flush()
    check(outcome.values.count == 2, "尾段未到期不收尾")
    recorder.finishForAppQuit()
    check(outcome.values.count == 3 && outcome.values.last?.0 == .operatorDisable, "尾段中退出：保留原结束原因收尾")
}

func sessionRecorderGapAndQuitTests() {
    let directory = sessionTestDirectory("gaps")
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = SessionTestClock()
    let recorder = testRecorder(clock)
    let outcome = SessionOutcome()
    recorder.onFinish = { _, reason, summary in outcome.record(reason, summary) }
    recorder.start(directory: directory)
    recorder.flush()

    // A：使能期间控制环节拍中断 120ms、UI 卡顿 210ms、丢包采样越线
    clock.mono = 400.0
    recorder.noteLink(connected: true, host: "127.0.0.1")
    recorder.begin(manifest: sessionTestManifest())
    feedTicks(recorder, clock, from: 400.0, count: 49)             // 到 400.98
    feedTicks(recorder, clock, from: 400.98, count: 1, step: 0.12) // 401.10：间隔 120ms
    feedTicks(recorder, clock, from: 401.10, count: 45)            // 到 402.0
    recorder.noteMark(.uiStall, milliseconds: 210, detail: "UI 冻结 >200ms")
    recorder.noteSample(SessionSample(lossPercent: 30, txCount: 50, rxCount: 35, batteryVolts: 12), dsEnabled: true)
    recorder.noteSample(SessionSample(lossPercent: 45, txCount: 100, rxCount: 55, batteryVolts: 12), dsEnabled: true)
    recorder.noteSample(SessionSample(lossPercent: 3, txCount: 150, rxCount: 145, batteryVolts: 12), dsEnabled: true)
    clock.mono = 402.0
    recorder.end(reason: .watchdog, detail: "UI 冻结 >200ms")

    // 尾段里再次使能：A 立即收尾，B 新开文件
    clock.mono = 402.6
    clock.wall = clock.wall.addingTimeInterval(0.6)
    recorder.begin(manifest: sessionTestManifest())
    recorder.flush()
    check(outcome.values.count == 1 && outcome.values.first?.0 == .watchdog, "尾段中再次使能：上一份按原原因收尾")
    let a = outcome.values.first?.1 ?? SessionSummary()
    check(a.tickGaps == 1 && a.maxTickGapMS == 120, "节拍中断记 1 次、最长 120ms（\(a.tickGaps) / \(a.maxTickGapMS)）")
    check(a.enabledTicks == 95 && a.sendFailures == 0, "使能期间 tick 总数 95（\(a.enabledTicks)）")
    check(a.uiStalls == 1 && a.maxUIStallMS == 210, "UI 卡顿 1 次、最长 210ms")
    check(a.highLossSeconds == 2 && abs(a.maxLossPercent - 45) < 0.001, "丢包越线 2 秒、峰值 45%")
    check(a.estop == false, "没有急停")

    // B：墙钟跳变（睡眠，单调钟停走）→ wall gap；随后使能中应用退出
    feedTicks(recorder, clock, from: 402.6, count: 50) // 到 403.6
    clock.wall = clock.wall.addingTimeInterval(32)
    recorder.pump()
    feedTicks(recorder, clock, from: 403.6, count: 50) // 到 404.6
    recorder.finishForAppQuit()
    check(outcome.values.count == 2 && outcome.values.last?.0 == .appQuit, "使能中退出：按 appQuit 收尾")
    let b = outcome.values.last?.1 ?? SessionSummary()
    check(b.wallGaps == 1 && b.tickGaps == 0, "墙钟跳变计 1 次、不误判为节拍中断（\(b.wallGaps) / \(b.tickGaps)）")

    let files = sessionTestFiles(directory)
    check(files.count == 2, "两份文件（\(files.count)）")
    guard let (urlA, linesA) = sessionTestFile(endingWith: .watchdog, in: directory),
          let (_, linesB) = sessionTestFile(endingWith: .appQuit, in: directory) else {
        check(false, "两份文件分别以 watchdog / appQuit 收尾")
        return
    }
    _ = urlA
    let gapsA = linesA.filter { $0["type"] as? String == "gap" }
    check(gapsA.count == 1 && gapsA.first?["kind"] as? String == "tick" && int(gapsA.first ?? [:], "ms") == 120,
          "A 文件有 1 条 tick gap（\(gapsA.count) 条）")
    let kindsA = types(linesA)
    check(kindsA == ["begin", "target", "ticks", "gap", "ticks", "mark", "sample", "sample", "sample", "disabled", "end"],
          "A 文件行序 = 时间序（\(kindsA)）")
    if let gapIndex = kindsA.firstIndex(of: "gap") {
        check(kindsA[gapIndex - 1] == "ticks" && kindsA[gapIndex + 1] == "ticks", "gap 行夹在前后两段 tick 之间")
    } else {
        check(false, "A 文件缺少 gap 行")
    }
    let gapsB = linesB.filter { $0["type"] as? String == "gap" }
    check(gapsB.count == 1 && gapsB.first?["kind"] as? String == "wall" && (int(gapsB.first ?? [:], "ms") ?? 0) >= 30_000,
          "B 文件有 1 条 wall gap（睡眠，\(gapsB.count) 条）")
    check(linesB.last?["reason"] as? String == "appQuit", "B 以 appQuit 收尾")

    // 应用层的顺序是「先落失能、后补标记」：失能瞬间之后 0.5 秒内的急停 / 看门狗标记归到这次使能……
    clock.mono = 500.0
    clock.wall = clock.wall.addingTimeInterval(100)
    recorder.begin(manifest: sessionTestManifest())
    feedTicks(recorder, clock, from: 500.0, count: 20)
    clock.mono = 500.5
    recorder.end(reason: .estop, detail: "Space")
    clock.mono = 500.51
    recorder.noteMark(.estop)
    recorder.finishForAppQuit()
    let atEnd = outcome.values.last?.1 ?? SessionSummary()
    check(atEnd.estop == true, "失能后补记的急停标记计入使能窗口")

    // ……更晚才到的标记不归
    clock.mono = 600.0
    clock.wall = clock.wall.addingTimeInterval(100)
    recorder.begin(manifest: sessionTestManifest())
    feedTicks(recorder, clock, from: 600.0, count: 20)
    clock.mono = 600.5
    recorder.end(reason: .watchdog, detail: "UI 冻结 >200ms")
    clock.mono = 601.2
    recorder.noteMark(.uiStall, milliseconds: 900)
    recorder.finishForAppQuit()
    let tooLate = outcome.values.last?.1 ?? SessionSummary()
    check(tooLate.uiStalls == 0, "失能 0.5 秒之后才到的看门狗标记不计入使能窗口")
}

func sessionRecorderOverflowTests() {
    // 没启动就 begin：不建文件、不崩
    let recorder = SessionRecorder(autoTimer: false)
    recorder.begin(manifest: sessionTestManifest())
    recorder.flush()
    recorder.finishForAppQuit()
    recorder.pump()

    // 缓冲写满：多余的 tick 丢弃，不崩；预卷只取最近 10 秒
    let directory = sessionTestDirectory("overflow")
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = SessionTestClock()
    let bounded = testRecorder(clock)
    let outcome = SessionOutcome()
    bounded.onFinish = { _, reason, summary in outcome.record(reason, summary) }
    bounded.start(directory: directory)
    bounded.flush()
    feedTicks(bounded, clock, from: 0, count: 5000) // 100 秒，远超 2048 格
    bounded.pump()
    clock.mono = 110.0
    clock.wall = clock.wall.addingTimeInterval(10)
    bounded.begin(manifest: sessionTestManifest())
    bounded.end(reason: .operatorDisable)
    bounded.finishForAppQuit()
    bounded.flush()
    let files = sessionTestFiles(directory)
    check(outcome.values.count == 1, "溢出后仍能正常收尾")
    let preRoll = runs(sessionTestLines(files.first ?? URL(fileURLWithPath: "/nonexistent"))).filter { $0.start < 0 }
    check(preRoll.reduce(0) { $0 + $1.count } == 500,
          "预卷最多 10 秒 = 500 拍（\(preRoll.reduce(0) { $0 + $1.count })）")

    // 事件文本超长截断；同一毫秒内不会覆盖已有文件（这里隔开 90 秒，只验第二份独立存在）
    clock.mono = 200.0
    clock.wall = clock.wall.addingTimeInterval(90)
    bounded.begin(manifest: sessionTestManifest())
    bounded.noteEvent(String(repeating: "x", count: 5000))
    bounded.end(reason: .operatorDisable)
    bounded.finishForAppQuit()
    bounded.flush()
    let all = sessionTestFiles(directory)
    check(all.count == 2, "两次使能两份文件（\(all.count)）")
    let eventLine = sessionTestLines(all.last ?? URL(fileURLWithPath: "/nonexistent"))
        .first { $0["type"] as? String == "event" && ($0["text"] as? String)?.contains("xxxx") == true } ?? [:]
    check((eventLine["text"] as? String)?.count == SessionLogFormat.maxEventCharacters + 1, "超长事件截断并加省略号")
}

func sessionMaintenanceTests() {
    let directory = sessionTestDirectory("maintenance")
    let outside = sessionTestDirectory("maintenance-target")
    defer {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: outside)
    }
    let fileManager = FileManager.default
    let now = Date(timeIntervalSince1970: 1_764_000_000)
    let ext = SessionLogFormat.fileExtension
    func write(_ name: String, _ text: String, age: TimeInterval, into folder: URL = directory) -> URL {
        let url = folder.appendingPathComponent("\(name).\(ext)")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        try? fileManager.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }
    let ended = "{\"type\":\"begin\",\"format\":1}\n{\"type\":\"end\",\"reason\":\"operatorDisable\"}\n"
    let unfinished = "{\"type\":\"begin\",\"format\":1}\n{\"type\":\"ticks\",\"runs\":[[50,3,0.000]]}\n"
    let a = write("session-a", unfinished, age: 60)
    let b = write("session-b", ended, age: 60)
    let c = write("session-c", "{\"type\":\"begin\",\"format\":1}\n{\"type\":\"ticks\",\"runs\":[[50,3", age: 60)
    let d = write("session-d", "{\"type\":\"begin\",\"format\":1}\n", age: 2)
    let other = directory.appendingPathComponent("notes.txt")
    try? "keep".write(to: other, atomically: true, encoding: .utf8)
    // 符号链接指向目录外的一份「没写完」的记录：不得被跟随、被改写
    let linkTarget = write("session-target", unfinished, age: 60, into: outside)
    let link = directory.appendingPathComponent("session-link.\(ext)")
    let hasSymlink = (try? fileManager.createSymbolicLink(at: link, withDestinationURL: linkTarget)) != nil

    let marked = SessionLogMaintenance.markUncleanExits(in: directory, now: now)
    check(marked.map(\.lastPathComponent) == [a, c].map(\.lastPathComponent).sorted(),
          "只给「没写完且不是刚改动」的文件补标记（\(marked.map(\.lastPathComponent))）")
    let linesA = sessionTestLines(a)
    check(linesA.last?["reason"] as? String == "uncleanExit", "补的 end 行原因 = uncleanExit")
    check(int(linesA.last ?? [:], "detectedAt") == 1_764_000_000_000, "补标记带发现时刻")
    check((summary(linesA.last ?? [:])["uncleanExit"] as? NSNumber)?.boolValue == true, "补标记的 summary 标明异常退出")
    let linesC = sessionTestLines(c)
    check(linesC.count == 3 && linesC[1].isEmpty && linesC[2]["reason"] as? String == "uncleanExit",
          "半行先补换行，end 行独立成行（\(linesC.count) 行）")
    check(sessionTestText(b) == ended, "已收尾的文件原样不动")
    check(sessionTestText(d) == "{\"type\":\"begin\",\"format\":1}\n", "刚改动的文件不碰")
    if hasSymlink {
        check(sessionTestText(linkTarget) == unfinished, "符号链接不跟随：目标文件不被改写")
    }
    check(SessionLogMaintenance.markUncleanExits(in: directory, now: now).isEmpty, "补过一次后不再重复补")

    // 保留策略：过期即删；未过期但总量超限时从最旧删起；非记录文件与符号链接不动
    let sizes = sessionTestDirectory("maintenance-sizes")
    defer { try? fileManager.removeItem(at: sizes) }
    let big = String(repeating: "x", count: 4096)
    write("session-expired", ended, age: 2 * 86_400, into: sizes)
    for index in 0..<4 {
        write("session-size-\(index)", "{\"type\":\"end\"}\n" + big, age: TimeInterval(100 - index), into: sizes)
    }
    let note = sizes.appendingPathComponent("notes.txt")
    try? "keep".write(to: note, atomically: true, encoding: .utf8)
    let sizeLink = sizes.appendingPathComponent("session-size-link.\(ext)")
    if hasSymlink { try? fileManager.createSymbolicLink(at: sizeLink, withDestinationURL: linkTarget) }

    // 4 份各 4112 字节：上限 20000 不触发；上限 10000 时删最旧的两份
    check(SessionLogMaintenance.prune(in: sizes, now: now, olderThan: 86_400, maxBytes: 20_000) == 1,
          "只删过期文件")
    check(sessionTestFiles(sizes).map(\.lastPathComponent)
            == ["session-size-0.mssession", "session-size-1.mssession", "session-size-2.mssession", "session-size-3.mssession"],
          "过期文件删掉后其余保留")
    check(SessionLogMaintenance.prune(in: sizes, now: now, olderThan: 86_400, maxBytes: 10_000) == 2,
          "总量超限：从最旧的删起")
    check(sessionTestFiles(sizes).map(\.lastPathComponent) == ["session-size-2.mssession", "session-size-3.mssession"],
          "留下最新的两份")
    check(fileManager.fileExists(atPath: note.path), "非记录文件不受清理影响")
    if hasSymlink { check(fileManager.fileExists(atPath: sizeLink.path), "符号链接本身也不被清理") }
}

// MARK: 真实控制环

/// DSClient 只读探针 + 记录器端到端：连上 → 使能 → 机器人重启断联 3 秒 → 自动失能 → 重连 → 尾段收尾。
/// 同时断言探针挂上之后，rebootOutageScenario 里那几条安全断言依然成立。
func sessionControlLoopScenario() {
    let directory = sessionTestDirectory("control-loop")
    defer { try? FileManager.default.removeItem(at: directory) }
    let server = ScenarioServer(controlPort: 12410, responsePort: 12430)
    guard server.start() else {
        // 安全场景不得在端口被占用时静默跳过
        check(false, "会话场景应答器启动失败（隔离端口 12410/12430 被占用？）——不得静默跳过")
        return
    }
    defer { server.stop() }

    let recorder = SessionRecorder() // 自带 1Hz 定时器：真实控制环 + 真实落盘
    let outcome = SessionOutcome()
    recorder.onFinish = { _, reason, summary in outcome.record(reason, summary) }
    recorder.start(directory: directory)

    let sink = ClientSink()
    let boot = Date()
    let client = DSClient()
    client.eventHandler = { event in
        sink.observe(event)
        switch event {
        case .commState(.connected(let host)):
            recorder.noteLink(connected: true, host: host)
        case .commState(.searching), .commState(.idle):
            recorder.noteLink(connected: false)
        case .autoDisabled(let reason):
            // 真实应用里由 DSModel 把 enabled 落 false（didSet → end）；这里直接表达同一动作
            recorder.end(reason: .autoDisable, detail: reason)
        default:
            break
        }
    }
    client.snapshotProvider = {
        var snap = DSClient.Snapshot()
        snap.control.enabled = Date().timeIntervalSince(boot) > 0.5
        return snap
    }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = 12410
    }
    client.tickObserver = { recorder.noteTick($0) }
    client.start()
    Thread.sleep(forTimeInterval: 0.6)
    recorder.begin(manifest: sessionTestManifest())
    Thread.sleep(forTimeInterval: 1.0)
    client.sendRequestPulse(RequestWord(rebootRoboRIO: true, restartCode: false)) // ≈1.6s：断联 3 秒
    // 静默 1.25s → 自动失能 ≈2.9s；应答恢复 ≈4.6s；尾段 +3s ≈7.6s 收尾
    Thread.sleep(forTimeInterval: 8.0)
    client.stop()

    var waited = 0
    while outcome.isEmpty, waited < 50 {
        Thread.sleep(forTimeInterval: 0.1)
        waited += 1
    }
    let selfFinalized = !outcome.isEmpty
    recorder.finishForAppQuit() // 没按期收尾就在这里被强制收尾；上面的 selfFinalized 会让断言失败

    sink.lock.lock()
    let connected = sink.connectedCount
    let autoDisabled = sink.autoDisabled
    let responses = sink.responses
    sink.lock.unlock()
    check(connected >= 2, "探针挂上后：断联前建链、恢复后重连（connected \(connected) 次）")
    check(autoDisabled >= 1, "探针挂上后：断联仍触发自动失能（\(autoDisabled) 次）")
    check(responses >= 24, "探针挂上后：应答持续抵达（\(responses) 条；按 8Hz 环境下限取值）")

    check(selfFinalized, "尾段在重连 3 秒后自行收尾，不需要外部推动")
    check(outcome.values.count == 1, "恰好一份记录收尾（\(outcome.values.count)）")
    let result = outcome.values.first ?? (.operatorDisable, SessionSummary())
    check(result.0 == .autoDisable, "结束原因 = 自动失能（\(result.0.rawValue)）")
    check(result.1.linkLostWhileEnabled == 1, "使能期间断链 1 次（\(result.1.linkLostWhileEnabled)）")
    check(result.1.sendFailures == 0, "回环上没有发送失败的 tick（\(result.1.sendFailures)）")
    // 约 2.3 秒的使能窗口：下限按项目的 8Hz 环境约定取值（本机实测约 50Hz）
    check(result.1.enabledTicks >= 16 && result.1.enabledResponses >= 16,
          "使能期间采到足量 tick 与应答（\(result.1.enabledTicks) / \(result.1.enabledResponses)）")
    check(result.1.enabledMS >= 1500 && result.1.enabledMS <= 4000, "使能时长约 2.3 秒（\(result.1.enabledMS)ms）")
    check(result.1.reconnectMS >= 1200 && result.1.reconnectMS <= 3500,
          "重连耗时约 1.7 秒（\(result.1.reconnectMS)ms）")

    guard let url = sessionTestFiles(directory).first else { check(false, "记录文件存在"); return }
    let lines = sessionTestLines(url)
    let kinds = types(lines)
    check(kinds.first == "begin" && kinds.last == "end", "真实控制环记录以 begin 开头、end 收尾")
    check(kinds.filter { $0 == "disabled" }.count == 1, "一次 disabled")
    check(marks(lines) == ["linkDown", "linkUp"], "真实链路：断开、重连两个标记（\(marks(lines))）")
    let codes = runs(lines).filter { $0.start >= 0 }.map(\.code)
    check(codes.allSatisfy { SessionTickCode.sent($0) }, "每一拍都发出了控制包")
    check(codes.contains { !SessionTickCode.connected($0) }, "时序里能看到连接标志落下")
    check(codes.contains { SessionTickCode.connected($0) && SessionTickCode.responses($0) >= 1 },
          "时序里能看到有应答的已连接 tick")
}

func runAllSessionLogTests() {
    runTest("sessionTickCode", sessionTickCodeTests)
    runTest("sessionJSONText", sessionJSONTextTests)
    runTest("sessionRecorderLifecycle", sessionRecorderLifecycleTests)
    runTest("sessionRecorderLinkLoss", sessionRecorderLinkLossTests)
    runTest("sessionRecorderGapAndQuit", sessionRecorderGapAndQuitTests)
    runTest("sessionRecorderOverflow", sessionRecorderOverflowTests)
    runTest("sessionMaintenance", sessionMaintenanceTests)
    runTest("sessionControlLoopScenario", sessionControlLoopScenario)
}
