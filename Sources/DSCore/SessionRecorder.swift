import Foundation

// MARK: - 使能诊断记录器（DSCore；不联网、不读设置、不弹窗）
//
// 线程模型（安全优先）：
// - noteTick 在控制环队列上调用（DSClient.tick 末尾的只读探针）：持锁写一个定长数组的下一格，
//   到期未取走就丢弃——不排队、不分配堆内存、不做 I/O、不触碰任何控制环状态；
// - 取走时在锁内只做一次数组交换（O(1)），压缩与落盘都在锁外、本类私有串行队列上；
// - 其余入口可在任意线程调用：时间戳在**调用瞬间**盖好（墙钟 + 单调钟），再 async 到该队列——
//   队列再忙，记录下来的也是事情发生的时刻，不是被处理的时刻；
// - 写任何一行之前，只落盘「发生时刻不晚于这件事」的 tick，更晚的留给后面：
//   文件的行序严格等于时间序，与队列快慢无关；
// - 落盘由本类自己的 1Hz 定时器驱动，不依赖主线程：主线程卡死恰恰是要记录的现象之一；
// - 任何写盘失败都只终止本次记录并回报，绝不抛出、绝不影响调用方。
//
// 一次记录的生命周期：begin（按下使能）→ enabled → end（失能，任意原因）→ tail（失能后继续
// 记到重连或超时，用来看重连花了多久）→ 写 end 行并关闭。尾段里再次使能 = 先收尾再开新文件。
// 上次运行没写 end 行的文件由 SessionLogMaintenance 在下次启动时补「异常退出」标记。

public final class SessionRecorder: @unchecked Sendable {

    public enum Diagnostic: Equatable, Sendable {
        case saved(fileName: String)
        case startFailed(fileName: String)
        case writeFailed(fileName: String)
    }

    private struct Entry {
        var at = 0.0
        var sent = false
        var connected = false
        var responses = 0
        var target = ""
    }

    private struct Run {
        var count: Int
        var code: Int
        var start: Double
    }

    private enum Phase { case idle, enabled, tail }

    /// 一份记录收尾后回调（文件已关闭）；在记录队列上执行。须在 start() 前设置。
    public var onFinish: ((URL, SessionEndReason, SessionSummary) -> Void)?
    /// 给应用层事件日志的回报；在记录队列上执行。须在 start() 前设置。
    public var onDiagnostic: ((Diagnostic) -> Void)?

    private let queue = DispatchQueue(label: "matchsticks.driverstaion.session-log", qos: .utility)
    private let ringLock = NSLock()
    private let ringCapacity = SessionLogFormat.ringCapacity
    /// 控制环写入 front（下标递增）；取走时整体换到 back，锁外处理
    private var front: [Entry]
    private var back: [Entry]
    private var frontCount = 0

    private let autoTimer: Bool
    private let wallClock: () -> Date
    private let monoClock: () -> Double
    private let redactions: [String]

    // 以下状态只属于 queue
    private var directory: URL?
    private var ticking = false
    private var phase: Phase = .idle
    private var handle: FileHandle?
    private var fileURL: URL?
    private var sessionID = ""
    private var metrics = SessionSummary()
    /// 已从控制环取走、尚未处理的 tick（时间升序）；backlogIndex 之前是已处理的
    private var backlog: [Entry] = []
    private var backlogIndex = 0
    /// 未记录期间保留的最近一段 tick（下一次 begin 的预卷）
    private var recentTicks: [Entry] = []
    private var eventRing: [(at: Date, text: String)] = []
    private var sampleRing: [(at: Date, sample: SessionSample)] = []
    private var targetIDs: [String: Int] = [:]
    private var targetOrder: [String] = []
    private var targetOverflowLogged: Set<String> = []
    private var pendingRuns: [String] = []
    private var openRun: Run?
    private var lastTickAt: Double?
    private var previousTickConnected = false
    private var lastDrainWall = Date()
    private var linkConnected = false
    private var linkEstablishedAtWall: Date?
    private var enabledAtWall = Date()
    private var enabledAtMono = 0.0
    /// nil = 仍在使能中
    private var enabledEndedAtMono: Double?
    private var enabledEndedAtWall = Date()
    private var endReason: SessionEndReason = .operatorDisable
    private var endDetail = ""
    private var tailDeadline = 0.0
    private var awaitingReconnect = false

    private static let fileNameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
        return formatter
    }()

    public static func defaultMonotonic() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    public static var defaultRedactions: [String] { [NSHomeDirectory()] }

    /// - Parameters:
    ///   - autoTimer: 默认 true，自带 1Hz 落盘定时器；测试传 false 并按节拍调用 pump()
    ///   - wallClock / monoClock: 可注入时钟（测试）。monoClock 须与 DSClient.TickTrace.at 同源
    ///   - redactions: 事件文本里出现这些前缀一律替换成 `~`（默认用户主目录，避免带出个人路径）
    public init(autoTimer: Bool = true,
                wallClock: @escaping () -> Date = Date.init,
                monoClock: @escaping () -> Double = SessionRecorder.defaultMonotonic,
                redactions: [String] = SessionRecorder.defaultRedactions) {
        self.autoTimer = autoTimer
        self.wallClock = wallClock
        self.monoClock = monoClock
        self.redactions = redactions.filter { !$0.isEmpty }
        front = Array(repeating: Entry(), count: SessionLogFormat.ringCapacity)
        back = Array(repeating: Entry(), count: SessionLogFormat.ringCapacity)
    }

    // MARK: 生命周期

    /// 建目录、给上次没写完的记录补标记、清理过期文件、启动 1Hz 定时器。幂等。
    public func start(directory: URL) {
        queue.async { [self] in
            guard self.directory == nil else { return }
            self.directory = directory
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = SessionLogMaintenance.markUncleanExits(in: directory, now: wallClock())
            _ = SessionLogMaintenance.prune(in: directory, now: wallClock())
            guard autoTimer, !ticking else { return }
            ticking = true
            scheduleSecondTick()
        }
    }

    /// 1Hz 落盘节拍。每拍只处理到「排队那一刻」为止：即使队列堵了一会儿、晚于失能瞬间的 tick 已经
    /// 进了缓冲，也不会赶在 end 被处理之前被算进使能期间。
    private func scheduleSecondTick() {
        let enqueuedAt = monoClock()
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.secondTick(until: enqueuedAt)
            if self.directory != nil { self.scheduleSecondTick() }
        }
    }

    /// 应用正常退出前调用（同步）：把正在进行的记录按 appQuit 收尾并落盘。
    public func finishForAppQuit() {
        let now = monoClock()
        queue.sync { [self] in
            guard phase != .idle else { return }
            if phase == .enabled { endOnQueue(.appQuit, detail: "", atMono: now) }
            finalizeOnQueue()
        }
    }

    /// 推进一拍（取走此刻之前的 tick 落盘、检查尾段是否到期）。autoTimer=false 时由测试或宿主按 1Hz 调用。
    public func pump() {
        let now = monoClock()
        queue.sync { [self] in secondTick(until: now) }
    }

    /// 等待此前提交的全部操作执行完（测试同步点）。
    public func flush() {
        queue.sync {}
    }

    // MARK: 输入（任意线程；时间戳在调用瞬间盖好）

    /// 控制环只读探针的落点（loop queue 上调用，见类注释）。
    public func noteTick(_ trace: DSClient.TickTrace) {
        ringLock.lock()
        if frontCount < ringCapacity {
            front[frontCount] = Entry(at: trace.at, sent: trace.sent, connected: trace.connected,
                                      responses: trace.responses, target: trace.target)
            frontCount += 1
        }
        ringLock.unlock()
    }

    /// 事件日志原文（DSModel.log 的每一行）。
    public func noteEvent(_ text: String) {
        let atWall = wallClock()
        let atMono = monoClock()
        queue.async { [self] in eventOnQueue(text, atWall: atWall, atMono: atMono) }
    }

    public func noteMark(_ kind: SessionMark, milliseconds: Int = -1, detail: String = "") {
        let atMono = monoClock()
        queue.async { [self] in markOnQueue(kind, milliseconds: milliseconds, detail: detail, atMono: atMono) }
    }

    public func noteSample(_ sample: SessionSample, dsEnabled: Bool) {
        let atWall = wallClock()
        let atMono = monoClock()
        queue.async { [self] in sampleOnQueue(sample, dsEnabled: dsEnabled, atWall: atWall, atMono: atMono) }
    }

    /// 链路状态变化（应用层按 commState 转换调用）。
    public func noteLink(connected: Bool, host: String = "") {
        let atWall = wallClock()
        let atMono = monoClock()
        queue.async { [self] in linkOnQueue(connected: connected, host: host, atWall: atWall, atMono: atMono) }
    }

    /// 按下使能：开一份新记录。若上一份还在尾段，先把它收尾。
    public func begin(manifest: SessionManifest) {
        let atWall = wallClock()
        let atMono = monoClock()
        queue.async { [self] in beginOnQueue(manifest, atWall: atWall, atMono: atMono) }
    }

    /// 使能结束（任意原因）。之后进入尾段，继续记到重连或超时。
    public func end(reason: SessionEndReason, detail: String = "") {
        let atWall = wallClock()
        let atMono = monoClock()
        queue.async { [self] in endOnQueue(reason, detail: detail, atMono: atMono, atWall: atWall) }
    }

    // MARK: 队列内部

    private func redacted(_ text: String) -> String {
        var out = text
        for prefix in redactions {
            out = out.replacingOccurrences(of: prefix, with: "~")
        }
        guard out.count > SessionLogFormat.maxEventCharacters else { return out }
        return String(out.prefix(SessionLogFormat.maxEventCharacters)) + "…"
    }

    private func write(_ line: String) {
        guard let handle else { return }
        do {
            try handle.write(contentsOf: Data((line + "\n").utf8))
        } catch {
            self.handle = nil
            try? handle.close()
            if let fileURL { onDiagnostic?(.writeFailed(fileName: fileURL.lastPathComponent)) }
        }
    }

    /// 每秒一拍：墙钟跳变 → 取走 limit 之前的 tick 落盘 → 尾段到期则收尾。
    private func secondTick(until limit: Double) {
        let wall = wallClock()
        let wallElapsed = wall.timeIntervalSince(lastDrainWall)
        lastDrainWall = wall
        guard phase != .idle else {
            drain(until: limit)
            return
        }
        if wallElapsed > SessionLogFormat.wallGapThreshold {
            var line = JSONLine()
            line.string("type", "gap")
            line.string("kind", "wall")
            line.double("t", monoClock() - enabledAtMono)
            line.int("ms", Int((wallElapsed * 1000).rounded()))
            write(line.line)
            if phase == .enabled { metrics.wallGaps += 1 }
        }
        drain(until: limit)
        if phase == .tail, monoClock() >= tailDeadline {
            finalizeOnQueue()
        }
    }

    /// 把控制环攒下的 tick 取走（锁内只做数组交换），按时间顺序处理到 limit 为止；
    /// 晚于 limit 的留给下一次——它们在时间上属于后面的事件。未记录时只留最近 preRollTicks 一段做预卷。
    private func drain(until limit: Double? = nil) {
        ringLock.lock()
        let pending = front
        front = back
        back = pending
        let count = frontCount
        frontCount = 0
        ringLock.unlock()
        guard count > 0 || (phase != .idle && backlogIndex < backlog.count) else { return }

        guard phase != .idle else {
            if count > 0 {
                let split = limit.map { bound in back[0..<count].firstIndex(where: { $0.at > bound }) ?? count } ?? count
                recentTicks.append(contentsOf: back[0..<split])
                if split < count { backlog.append(contentsOf: back[split..<count]) }
            }
            if let newest = recentTicks.last?.at {
                let cutoff = newest - SessionLogFormat.preRollTicks
                let firstKept = recentTicks.firstIndex(where: { $0.at >= cutoff }) ?? recentTicks.count
                if firstKept > 0 { recentTicks.removeFirst(firstKept) }
            }
            return
        }
        if count > 0 { backlog.append(contentsOf: back[0..<count]) }
        while backlogIndex < backlog.count {
            let entry = backlog[backlogIndex]
            if let limit, entry.at > limit { break }
            backlogIndex += 1
            appendTick(entry, preRoll: false)
        }
        if backlogIndex == backlog.count {
            backlog.removeAll(keepingCapacity: true)
            backlogIndex = 0
        } else if backlogIndex >= 1024 {
            backlog.removeFirst(backlogIndex)
            backlogIndex = 0
        }
        emitRuns()
    }

    private func appendTick(_ entry: Entry, preRoll: Bool) {
        // 按 tick 自己的时间戳判断它是否落在使能窗口内：使能窗口 = [按下使能, 失能瞬间]
        let counts = !preRoll && entry.at >= enabledAtMono && (enabledEndedAtMono.map { entry.at < $0 } ?? true)
        let code = SessionTickCode.make(sent: entry.sent, connected: entry.connected,
                                        responses: entry.responses, targetID: targetID(for: entry.target))
        let t = entry.at - enabledAtMono
        var brokenByGap = false
        if let last = lastTickAt, !preRoll {
            let gap = entry.at - last
            if gap > SessionLogFormat.tickGapThreshold {
                emitRuns()
                var line = JSONLine()
                line.string("type", "gap")
                line.string("kind", "tick")
                line.double("t", t)
                line.int("ms", Int((gap * 1000).rounded()))
                write(line.line)
                brokenByGap = true
                if counts {
                    metrics.tickGaps += 1
                    metrics.maxTickGapMS = max(metrics.maxTickGapMS, Int((gap * 1000).rounded()))
                }
            }
        }
        if let run = openRun, run.code != code || brokenByGap {
            pendingRuns.append("[\(run.count),\(run.code),\(JSONText.fixed(run.start, decimals: 3))]")
            openRun = nil
        }
        if openRun == nil { openRun = Run(count: 0, code: code, start: t) }
        openRun?.count += 1
        lastTickAt = entry.at
        if counts {
            metrics.enabledTicks += 1
            if !entry.sent { metrics.sendFailures += 1 }
            metrics.enabledResponses += entry.responses
            if previousTickConnected && !entry.connected {
                metrics.linkLostWhileEnabled += 1
                if metrics.firstLinkLostAtMS < 0 { metrics.firstLinkLostAtMS = Int((max(0, t) * 1000).rounded()) }
            }
        }
        previousTickConnected = entry.connected
    }

    private func emitRuns() {
        if let run = openRun {
            pendingRuns.append("[\(run.count),\(run.code),\(JSONText.fixed(run.start, decimals: 3))]")
            openRun = nil
        }
        guard !pendingRuns.isEmpty else { return }
        var line = JSONLine()
        line.string("type", "ticks")
        line.raw("runs", "[" + pendingRuns.joined(separator: ",") + "]")
        write(line.line)
        pendingRuns.removeAll(keepingCapacity: true)
    }

    /// 目标编号按首次出现顺序分配（最多 16 个）；记录中遇到新目标时追加一行 target。
    /// 超过 16 个时后来者只能复用编号 15，地址写进事件日志留痕。
    private func targetID(for address: String) -> Int {
        if let id = targetIDs[address] { return id }
        let id: Int
        if targetOrder.count < 16 {
            id = targetOrder.count
            targetOrder.append(address)
            if phase != .idle {
                var line = JSONLine()
                line.string("type", "target")
                line.int("id", id)
                line.string("address", address)
                write(line.line)
            }
        } else {
            id = 15
            if !targetOverflowLogged.contains(address), phase != .idle {
                targetOverflowLogged.insert(address)
                var line = JSONLine()
                line.string("type", "event")
                line.double("t", monoClock() - enabledAtMono)
                line.string("text", "target #15 reused for \(address)")
                write(line.line)
            }
        }
        targetIDs[address] = id
        return id
    }

    private func eventOnQueue(_ raw: String, atWall: Date, atMono: Double) {
        let text = redacted(raw)
        eventRing.append((at: atWall, text: text))
        if eventRing.count > SessionLogFormat.preRollEventCount {
            eventRing.removeFirst(eventRing.count - SessionLogFormat.preRollEventCount)
        }
        guard phase != .idle else { return }
        drain(until: atMono)
        var line = JSONLine()
        line.string("type", "event")
        line.double("t", atMono - enabledAtMono)
        line.string("text", text)
        write(line.line)
    }

    private func markOnQueue(_ kind: SessionMark, milliseconds: Int, detail: String, atMono: Double) {
        guard phase != .idle else { return }
        drain(until: atMono)
        var line = JSONLine()
        line.string("type", "mark")
        line.double("t", atMono - enabledAtMono)
        line.string("kind", kind.rawValue)
        if milliseconds >= 0 { line.int("ms", milliseconds) }
        let text = redacted(detail)
        if !text.isEmpty { line.string("detail", text) }
        write(line.line)
        // 归到使能窗口的标记：使能期间的都算；失能瞬间紧接着出现的看门狗 / 急停也算——
        // 应用层是先落 enabled=false、再记标记，标记被处理时已经进了尾段
        let duringEnabled = phase == .enabled
        let atEnd = enabledEndedAtMono.map { atMono >= $0 && atMono - $0 <= SessionLogFormat.endMarkWindow } ?? false
        switch kind {
        case .uiStall where duringEnabled || (atEnd && endReason == .watchdog):
            metrics.uiStalls += 1
            metrics.maxUIStallMS = max(metrics.maxUIStallMS, max(0, milliseconds))
        case .estop where duringEnabled || (atEnd && endReason == .estop):
            metrics.estop = true
        case .uiStall, .estop, .sleep, .wake:
            break
        }
    }

    private func sampleOnQueue(_ sample: SessionSample, dsEnabled: Bool, atWall: Date, atMono: Double) {
        sampleRing.append((at: atWall, sample: sample))
        if sampleRing.count > SessionLogFormat.preRollSampleCount {
            sampleRing.removeFirst(sampleRing.count - SessionLogFormat.preRollSampleCount)
        }
        guard phase != .idle else { return }
        drain(until: atMono)
        write(sample.line(t: atMono - enabledAtMono, dsEnabled: dsEnabled, connected: linkConnected))
        guard phase == .enabled else { return }
        metrics.maxLossPercent = max(metrics.maxLossPercent, sample.lossPercent)
        if sample.lossPercent > SessionLogFormat.highLossPercent { metrics.highLossSeconds += 1 }
        if sample.robotWatchdogNotFed { metrics.robotWatchdogNotFedSeconds += 1 }
        if sample.brownout { metrics.brownoutSeconds += 1 }
    }

    private func linkOnQueue(connected: Bool, host: String, atWall: Date, atMono: Double) {
        let wasConnected = linkConnected
        linkConnected = connected
        if connected {
            linkEstablishedAtWall = atWall
            if awaitingReconnect {
                metrics.reconnectMS = max(0, Int(((atMono - (enabledEndedAtMono ?? atMono)) * 1000).rounded()))
                awaitingReconnect = false
                tailDeadline = min(tailDeadline, atMono + SessionLogFormat.tailWhenConnected)
            }
        }
        guard phase != .idle, wasConnected != connected else { return }
        drain(until: atMono)
        var line = JSONLine()
        line.string("type", "mark")
        line.double("t", atMono - enabledAtMono)
        line.string("kind", connected ? "linkUp" : "linkDown")
        let text = redacted(host)
        if !text.isEmpty { line.string("detail", text) }
        write(line.line)
    }

    private func beginOnQueue(_ manifest: SessionManifest, atWall: Date, atMono: Double) {
        guard directory != nil else { return }
        // 尾段中再次使能：晚于这一刻的 tick 属于新记录，上一份只收到此刻为止
        drain(until: atMono)
        if phase != .idle { finalizeOnQueue(until: atMono) }

        sessionID = UUID().uuidString
        let stamp = Self.fileNameFormatter.string(from: atWall)
        var fileName = "session-\(stamp).\(SessionLogFormat.fileExtension)"
        // 同一毫秒内已有文件（系统时间被拨回等罕见情形）：接一段 id，绝不覆盖已有记录
        if FileManager.default.fileExists(atPath: directory!.appendingPathComponent(fileName).path) {
            fileName = "session-\(stamp)-\(sessionID.prefix(8)).\(SessionLogFormat.fileExtension)"
        }
        let url = directory!.appendingPathComponent(fileName)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            onDiagnostic?(.startFailed(fileName: fileName))
            return
        }
        self.handle = handle
        fileURL = url
        enabledAtWall = atWall
        enabledAtMono = atMono
        enabledEndedAtMono = nil
        lastDrainWall = atWall
        metrics = SessionSummary()
        pendingRuns.removeAll(keepingCapacity: true)
        openRun = nil
        lastTickAt = nil
        previousTickConnected = linkConnected
        phase = .enabled

        let connectedBefore = linkConnected
            ? max(0, Int((atWall.timeIntervalSince(linkEstablishedAtWall ?? atWall) * 1000).rounded()))
            : -1
        write(manifest.beginLine(id: sessionID, startedAtMS: SessionLogMaintenance.milliseconds(atWall),
                                 connectedBeforeMS: connectedBefore))
        // 已知目标先列表，预卷里的编码才解析得开
        for (id, address) in targetOrder.enumerated() {
            var line = JSONLine()
            line.string("type", "target")
            line.int("id", id)
            line.string("address", address)
            write(line.line)
        }
        // 预卷：连上机器人之后的事件、最近一分钟的采样、按下使能前 10 秒的 tick
        let eventsSince = linkConnected ? (linkEstablishedAtWall ?? .distantPast) : .distantPast
        for item in eventRing where item.at >= eventsSince {
            var line = JSONLine()
            line.string("type", "event")
            line.double("t", -atWall.timeIntervalSince(item.at))
            line.string("text", item.text)
            write(line.line)
        }
        for item in sampleRing {
            write(item.sample.line(t: -atWall.timeIntervalSince(item.at), dsEnabled: false, connected: linkConnected))
        }
        let preRoll = recentTicks
        recentTicks.removeAll(keepingCapacity: true)
        for entry in preRoll { appendTick(entry, preRoll: true) }
        emitRuns()
        // 此刻之前尚未处理的 tick（上一份尾段 / 未记录阶段留下的）归这份记录；更晚的属于后面的事件
        drain(until: atMono)
    }

    private func endOnQueue(_ reason: SessionEndReason, detail: String, atMono: Double, atWall: Date = Date()) {
        guard phase == .enabled else { return }
        // 使能窗口内的 tick 先落盘，disabled 行才是时间序上的下一行
        drain(until: atMono)
        enabledEndedAtMono = atMono
        enabledEndedAtWall = atWall
        endReason = reason
        endDetail = redacted(detail)
        metrics.enabledMS = max(0, Int(((atMono - enabledAtMono) * 1000).rounded()))
        awaitingReconnect = !linkConnected
        tailDeadline = atMono + (linkConnected ? SessionLogFormat.tailWhenConnected : SessionLogFormat.tailAfterLinkLoss)
        phase = .tail
        var line = JSONLine()
        line.string("type", "disabled")
        line.double("t", atMono - enabledAtMono)
        line.string("reason", reason.rawValue)
        if !endDetail.isEmpty { line.string("detail", endDetail) }
        write(line.line)
    }

    private func finalizeOnQueue(until limit: Double? = nil) {
        let reason = endReason
        let detail = endDetail
        drain(until: limit) // 尾段的 tick 落盘；带 limit 时只到那一时刻
        let summary = metrics
        let endedAt = wallClock()
        phase = .idle
        var closed = false
        if let handle {
            var line = JSONLine()
            line.string("type", "end")
            line.double("t", monoClock() - enabledAtMono)
            line.int("endedAt", SessionLogMaintenance.milliseconds(endedAt))
            line.int("enabledEndedAt", SessionLogMaintenance.milliseconds(enabledEndedAtWall))
            line.string("reason", reason.rawValue)
            if !detail.isEmpty { line.string("detail", detail) }
            line.raw("summary", summary.json)
            write(line.line)
            closed = self.handle != nil // write 失败时句柄已被置空，这份文件不完整，不回报
            handle.synchronizeFile()
            try? handle.close()
        }
        self.handle = nil
        let url = fileURL
        fileURL = nil
        if let url, closed {
            onDiagnostic?(.saved(fileName: url.lastPathComponent))
            onFinish?(url, reason, summary)
        }
    }
}
