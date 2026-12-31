import Foundation

struct AIRunStepCadence {
    private static let tickNanos = UInt64(AIRunStep.tickSeconds * 1_000_000_000)
    /// 相邻两拍之间至少留出半个拍
    private static let minimumGapNanos = Self.tickNanos / 2
    private var startNanos: UInt64
    private var index: UInt64 = 0

    init(startNanos: UInt64) { self.startNanos = startNanos }

    /// 下一拍该开始的时刻。
    ///
    /// 正常是网格上的下一点：抖动不累积，平均仍是 50Hz，晚一点的拍之后缩短一点间隔就并回网格。
    /// 这一拍被系统抢占、晚过半个拍时不补拍：后面每一拍顺延到距上一拍干完至少半个拍，再自己并回网格。
    /// 返回值恒在 now 之后，run() 每两拍之间都睡得下来，不会无休眠地连发。
    /// 网格不重排，晚掉的拍只是挪后、不会被跳过：ADR-0023 要求样本个数不随抖动变。
    mutating func nextDue(reset: Bool, now: UInt64) -> UInt64 {
        if reset {
            startNanos = now
            index = 0
        }
        index += 1
        return max(startNanos + index * Self.tickNanos, now + Self.minimumGapNanos)
    }
}

// MARK: - run-step：一次原子试验（AI CLI Phase 2，ADR-0023）
//
// 一次调用 = 一份有界的试验：预置参数 → 等它们生效 → 使能并在 t=0 写阶跃 → 按 50Hz 在宿主本地推进 →
// 到点或异常立刻收尾（失能、虚拟输入归零）→ 交出时间序列与指标。
//
// 全程不依赖调用方中途往返：续约由引擎每一拍自己完成。IPC 会话线程只负责把帧转走，以及在对端消失时调 abort。
// 试验跑在自己的线程上，绝不在 I/O 上阻塞：帧先排队，由会话线程取。
//
// 收尾只有一条路 finish：先让控制面失能归零（同步，含补发失能帧），再把最后一帧交出去。
// 所有终止路径都经过它，所以不会出现「已经失能却没交出结果」或者反过来的状态。

/// 一份校验过的 run-step 请求。
public struct AIRunStepRequest: Sendable, Equatable {
    /// 一次带类型的 NT4 写入。
    public struct Write: Sendable, Equatable {
        public let topic: String
        public let type: String
        public let value: AIJSON

        public init(topic: String, type: String, value: AIJSON) {
            self.topic = topic
            self.type = type
            self.value = value
        }

        /// 与 IPC 的 nt.set 同一个参数对象。
        public var params: AIJSON {
            ["topic": .string(topic), "type": .string(type), "value": value]
        }
    }

    public var mode: AIRobotMode = .teleop
    /// 从使能算起的运行时长，秒
    public var duration: TimeInterval
    /// 使能之前写下去的参数
    public var presets: [Write] = []
    /// t=0（使能的那一拍）写下去的阶跃
    public var step: Write?
    /// 预置写完之后、使能之前留的等待，拍：给参数生效的时间，也给上一次留下的运动停下的时间
    public var settleTicks = AIRunStep.defaultSettleTicks
    /// 试验期间一直保持的虚拟输入
    public var input: AIControlInput?
    /// 采样的主题
    public var topics: [String] = []
    public var sampleIntervalTicks = 1
    /// 算阶跃响应指标的那一路被控量
    public var response: String?
    /// 阶跃的目标值
    public var setpoint: Double?

    public init(duration: TimeInterval) {
        self.duration = duration
    }

    public var json: AIJSON {
        var object: [String: AIJSON] = [
            "mode": .string(mode.rawValue),
            "duration": .double(duration),
            "presets": .array(presets.map { $0.params }),
            "settleTicks": .int(Int64(settleTicks)),
            "topics": .array(topics.map(AIJSON.string)),
            "sampleIntervalTicks": .int(Int64(sampleIntervalTicks)),
        ]
        object["step"] = step.map { $0.params } ?? .null
        object["input"] = input.map { $0.json } ?? .null
        object["response"] = response.map(AIJSON.string) ?? .null
        object["setpoint"] = setpoint.map { .double($0) } ?? .null
        return .object(object)
    }

    /// 从 IPC 参数解析并校验。maximumDuration 是护栏里的单次使能时长上限。
    public static func parse(_ params: AIJSON, maximumDuration: TimeInterval) throws -> AIRunStepRequest {
        var request = AIRunStepRequest(duration: 0)
        let modeValue = params["mode"]
        if case .null = modeValue {
            request.mode = .teleop
        } else if let text = modeValue.stringValue, let mode = AIRobotMode(rawValue: text), mode != .practice {
            request.mode = mode
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_mode")
        }
        guard let duration = number(params["duration"]), duration.isFinite, duration > 0 else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_duration")
        }
        guard duration <= maximumDuration else {
            throw AIDenial(code: .exceededLimit, reason: "enable_duration_exceeds_limit", missing: "maxEnableDurationSeconds")
        }
        request.duration = duration
        if case .null = params["params"] {
        } else if let list = params["params"].arrayValue {
            guard list.count <= AIRunStep.maximumPresetWrites else {
                throw AIDenial(code: .exceededLimit, reason: "too_many_writes", data: ["limit": .int(Int64(AIRunStep.maximumPresetWrites))])
            }
            request.presets = try list.map(write)
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_params")
        }
        if case .null = params["step"] {
        } else {
            request.step = try write(params["step"])
        }
        guard request.presets.count + (request.step == nil ? 0 : 1) <= AIRunStep.maximumPresetWrites else {
            throw AIDenial(code: .exceededLimit, reason: "too_many_writes", data: ["limit": .int(Int64(AIRunStep.maximumPresetWrites))])
        }
        let settle = try integer(params, "settleTicks", default: Int64(AIRunStep.defaultSettleTicks))
        guard let settle = Int(exactly: settle), AIRunStep.settleTicksRange.contains(settle) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_settle_ticks")
        }
        request.settleTicks = settle
        if case .null = params["input"] {
        } else {
            request.input = try AIControlInput.parse(params["input"])
        }
        if case .null = params["topics"] {
            throw AIDenial(code: .invalidArgument, reason: "topics_required")
        }
        guard let topics = params["topics"].arrayValue else { throw AIDenial(code: .invalidArgument, reason: "invalid_topic") }
        guard topics.count <= AIRunStep.maximumTopics else {
            throw AIDenial(code: .exceededLimit, reason: "too_many_topics", data: ["limit": .int(Int64(AIRunStep.maximumTopics))])
        }
        var seen = Set<String>()
        for item in topics {
            guard let topic = item.stringValue, AIPolicy.isValidTopicName(topic), seen.insert(topic).inserted else {
                throw AIDenial(code: .invalidArgument, reason: "invalid_topic")
            }
            request.topics.append(topic)
        }
        let interval = try integer(params, "sampleIntervalTicks", default: 1)
        guard let interval = Int(exactly: interval), AIRunStep.sampleIntervalRange.contains(interval) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_sample_interval_ticks")
        }
        request.sampleIntervalTicks = interval
        if case .null = params["response"] {
        } else if let response = params["response"].stringValue, AIPolicy.isValidTopicName(response) {
            request.response = response
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_topic")
        }
        if case .null = params["setpoint"] {
        } else if let setpoint = number(params["setpoint"]), setpoint.isFinite {
            request.setpoint = setpoint
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_setpoint")
        }
        // 阶跃响应指标要一路数值列与一个目标值。没指明被控量时取 PID 被控对象的被控量（采了它才用），
        // 目标值取阶跃写入的数值：这是 PID 阶跃试验最常见的样子，别的试验请显式给 --response 与 --setpoint
        if request.response == nil, request.topics.contains(AISimTopics.measurement), request.step != nil {
            request.response = AISimTopics.measurement
        }
        if request.setpoint == nil, let step = request.step, case .double(let value) = step.value, value.isFinite {
            request.setpoint = value
        } else if request.setpoint == nil, let step = request.step, case .int(let value) = step.value {
            request.setpoint = Double(value)
        }
        // 先按数值个数拒绝必然超限的请求；实际取值继续受运行期编码字节预算约束。
        let budget = AIRunStep.seriesValueCount(duration: request.duration, sampleIntervalTicks: interval, topicCount: request.topics.count)
        guard budget <= AIRunStep.maximumSeriesValues else {
            throw AIDenial(code: .exceededLimit, reason: "series_budget_exceeded",
                           data: ["needed": .int(Int64(budget)), "limit": .int(Int64(AIRunStep.maximumSeriesValues))])
        }
        return request
    }

    private static func write(_ json: AIJSON) throws -> Write {
        _ = try typedValue(json)
        return Write(topic: json["topic"].stringValue ?? "", type: json["type"].stringValue ?? "", value: json["value"])
    }

    /// 一次写入的参数对象认识的键：step 与 params 的每个元素、IPC 的 nt.set 都是这三个。
    private static let allowedWriteKeys: Set<String> = ["topic", "type", "value"]

    /// 参数对象 → 带类型的值。主题、类型、取值任一不合格都给出对应的原因标识。
    /// 只收对象，键必须都认识：夹带的伪造审批/提权字段不静默忽略，与请求顶层同一个口径（#262）。
    static func typedValue(_ json: AIJSON) throws -> NT4Client.Value {
        guard let object = json.objectValue else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_params")
        }
        if let denial = AIControlPlane.unknownParameter(object, allowed: allowedWriteKeys) { throw denial }
        guard let topic = json["topic"].stringValue, AIPolicy.isValidTopicName(topic) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_topic")
        }
        guard let type = json["type"].stringValue, NT4Client.Value.writableTypeNames.contains(type) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_type")
        }
        guard let value = NT4Client.Value(typed: ["type": json["type"], "value": json["value"]]) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_value")
        }
        return value
    }

    private static func integer(_ params: AIJSON, _ key: String, default fallback: Int64) throws -> Int64 {
        let value = params[key]
        if case .null = value { return fallback }
        guard let number = value.intValue else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_\(AIControlPlane.identifier(key))")
        }
        return number
    }

    private static func number(_ value: AIJSON) -> Double? {
        value.doubleValue ?? value.intValue.map { Double($0) }
    }
}

/// 一次试验的结果：时间序列、指标、预置写入的落地情况，以及它是怎么结束的。
public enum AIRunStepReport {
    public struct Outcome: Sendable {
        public var request: AIRunStepRequest
        public var series: AISampleSeries
        /// 每一条预置写入：参数 + 是否真的写下去了
        public var applied: [AIJSON]
        public var stepWritten: Bool
        public var ticks: Int
        public var elapsed: TimeInterval
        /// nil 表示正常到点
        public var failure: AIDenial?
        /// 续约晚了几次（正常恒为 0；记下来是为了排查节拍被拖垮的运行）
        public var lateRenewals: Int
        /// failure 为 nil 时的正常收尾原因（如持有者自己收尾的 disabled_by_owner）；nil 表示到点 duration_elapsed
        public var endReason: String?

        public init(request: AIRunStepRequest, series: AISampleSeries, applied: [AIJSON], stepWritten: Bool,
                    ticks: Int, elapsed: TimeInterval, failure: AIDenial?, lateRenewals: Int = 0,
                    endReason: String? = nil) {
            self.request = request
            self.series = series
            self.applied = applied
            self.stepWritten = stepWritten
            self.ticks = ticks
            self.elapsed = elapsed
            self.failure = failure
            self.lateRenewals = lateRenewals
            self.endReason = endReason
        }
    }

    /// 指标。每一列数值列都有统计；阶跃响应只在指明了被控量与目标值时给；视觉与电压的常用项另成一个摘要。
    public static func metrics(for series: AISampleSeries, response: String?, setpoint: Double?) -> AIJSON {
        var columns: [String: AIJSON] = [:]
        for name in series.columnNames.dropFirst() {
            columns[name] = AIRunStepMetrics.statistics(times: series.times, values: series.numbers(column: name))
        }
        var metrics: [String: AIJSON] = ["columns": .object(columns)]
        if let response, let setpoint {
            metrics["stepResponse"] = AIRunStepMetrics.stepResponse(times: series.times, values: series.numbers(column: response),
                                                                    setpoint: setpoint)
        } else {
            metrics["stepResponse"] = .null
        }
        var summary: [String: AIJSON] = [:]
        let battery = series.numbers(column: "batteryVolts").compactMap { $0 }
        summary["minimumBatteryVolts"] = battery.min().map { .double(AIRunStep.rounded($0)) } ?? .null
        let enabled = series.values(column: "robotEnabled").filter { $0.boolValue == true }.count
        summary["enabledSamples"] = .int(Int64(enabled))
        var vision: [String: AIJSON] = [:]
        if series.topics.contains(AISimTopics.latencyMs) {
            let latency = series.numbers(column: AISimTopics.latencyMs).compactMap { $0 }
            vision["latencyMsMean"] = latency.isEmpty ? .null : .double(AIRunStep.rounded(latency.reduce(0, +) / Double(latency.count)))
            vision["latencyMsMax"] = latency.max().map { .double(AIRunStep.rounded($0)) } ?? .null
        }
        if series.topics.contains(AISimTopics.droppedFrames) {
            // 丢帧数是计数，给整数
            vision["droppedFramesDelta"] = .int(clampedInt64(columns[AISimTopics.droppedFrames]?["delta"].doubleValue ?? 0))
        }
        if series.topics.contains(AISimTopics.estimateError) {
            vision["estimateErrorMean"] = columns[AISimTopics.estimateError]?["mean"] ?? .null
        }
        if series.topics.contains(AISimTopics.trackingError) {
            vision["trackingErrorMean"] = columns[AISimTopics.trackingError]?["mean"] ?? .null
        }
        summary["vision"] = vision.isEmpty ? .null : .object(vision)
        metrics["summary"] = .object(summary)
        return .object(metrics)
    }

    private static func clampedInt64(_ value: Double) -> Int64 {
        if value.isNaN { return 0 }
        if value >= Double(Int64.max) { return Int64.max }
        if value <= Double(Int64.min) { return Int64.min }
        return Int64(value.rounded())
    }

    public static func build(_ outcome: Outcome) -> AIJSON {
        var object: [String: AIJSON] = [
            "status": outcome.failure == nil ? "completed" : "aborted",
            "reason": .string(outcome.failure?.reason ?? outcome.endReason ?? "duration_elapsed"),
            "mode": .string(outcome.request.mode.rawValue),
            "durationS": .double(outcome.request.duration),
            "elapsedS": .double(AIRunStep.rounded(outcome.elapsed)),
            "tickHz": .int(Int64((1 / AIRunStep.tickSeconds).rounded())),
            "ticks": .int(Int64(outcome.ticks)),
            "sampleIntervalTicks": .int(Int64(outcome.request.sampleIntervalTicks)),
            "settleTicks": .int(Int64(outcome.request.settleTicks)),
            "presets": .array(outcome.applied),
            "stepWritten": .bool(outcome.stepWritten),
            "series": outcome.series.json(),
            "metrics": metrics(for: outcome.series, response: outcome.request.response, setpoint: outcome.request.setpoint),
        ]
        object["code"] = outcome.failure.map { .string($0.code.rawValue) } ?? .null
        object["step"] = outcome.request.step.map { $0.params } ?? .null
        object["input"] = outcome.request.input.map { $0.json } ?? .null
        object["lateRenewals"] = .int(Int64(outcome.lateRenewals))
        let full = AIJSON.object(object)
        let fullBytes = AIJSON.encodeToString(AIIPC.response(id: .int(Int64.max), result: full, final: true)).utf8.count
        guard fullBytes > AIRunStep.maximumEncodedSeriesBytes else { return full }

        let failure = outcome.failure ?? AIDenial(code: .exceededLimit, reason: "series_budget_exceeded")
        let compact: [String: AIJSON] = [
            "status": "aborted",
            "reason": .string(String(failure.reason.prefix(128))),
            "code": .string(failure.code.rawValue),
            "mode": .string(outcome.request.mode.rawValue),
            "durationS": .double(outcome.request.duration),
            "elapsedS": .double(AIRunStep.rounded(outcome.elapsed)),
            "tickHz": .int(Int64((1 / AIRunStep.tickSeconds).rounded())),
            "ticks": .int(Int64(outcome.ticks)),
            "sampleIntervalTicks": .int(Int64(outcome.request.sampleIntervalTicks)),
            "settleTicks": .int(Int64(outcome.request.settleTicks)),
            "stepWritten": .bool(outcome.stepWritten),
            "lateRenewals": .int(Int64(outcome.lateRenewals)),
            "seriesOmitted": true,
            "seriesSamples": .int(Int64(outcome.series.sampleCount)),
            "seriesBytes": .int(Int64(fullBytes)),
            "series": ["omitted": true, "samples": .int(Int64(outcome.series.sampleCount))],
            "metrics": .null,
            "presets": .array([]),
            "step": .null,
            "input": .null,
        ]
        return .object(compact)
    }
}

/// 一个进行中的 run-step。宿主的会话线程逐帧取，对端消失时调 abort。
public final class AIRunStepEngine: AIIPCControlStream, @unchecked Sendable {
    private enum Phase: Equatable { case preset, settle, arm, running }

    /// 引擎线程用的时钟与休眠。生产用系统的单调时钟；测试注入受控时钟，把「线程被系统抢占」确定性地摆到某一拍上。
    struct Clock: Sendable {
        var now: @Sendable () -> UInt64
        var sleep: @Sendable (TimeInterval) -> Void

        static let system = Clock(now: { DispatchTime.now().uptimeNanoseconds },
                                  sleep: { Thread.sleep(forTimeInterval: $0) })
    }

    private let plane: AIControlPlane
    private let session: String
    public let request: AIRunStepRequest
    private let clock: Clock
    private let condition = NSCondition()
    private var frames: [AIIPCControlFrame] = []
    /// 最后一帧已经入队
    private var closed = false
    private var finishing = false
    private var abortRequest: AIDenial?
    private var abortInFlight = 0
    private var sequence: Int64 = 0

    // 以下只在引擎线程上用
    private var phase = Phase.preset
    private var series: AISampleSeries
    private var applied: [AIJSON] = []
    private var stepWritten = false
    private var leaseID: Int64?
    private var generation: UInt64?
    private var ticks = 0
    /// 到点要走的拍数；试验走满它才收尾，不看墙钟（#287）
    private var ticksWanted = 0
    private var settled = 0
    private var enabledNanos: UInt64 = 0
    private var nextProgressNanos: UInt64 = 0
    private var lateRenewals = 0

    private static let progressIntervalNanos: UInt64 = 500_000_000
    private static let tickNanos = UInt64(AIRunStep.tickSeconds * 1_000_000_000)

    /// 只解析校验，不占试验位也不碰控制面。校验不过在这里就抛出去，试验算没有开始过。
    public convenience init(plane: AIControlPlane, session: String, request: AIRunStepRequest) {
        self.init(plane: plane, session: session, request: request, clock: .system)
    }

    /// clock 只为测试注入；宿主一律走上面那个公开的构造器，用系统时钟。
    init(plane: AIControlPlane, session: String, request: AIRunStepRequest, clock: Clock) {
        self.plane = plane
        self.session = session
        self.request = request
        self.clock = clock
        series = AISampleSeries(topics: request.topics, sampleIntervalTicks: request.sampleIntervalTicks)
    }

    public var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }

    /// 占住试验位并起线程。占不到位（另一个试验进行中、目标没挂上、链路不通）时抛 AIDenial。
    public func launch() throws {
        let reserved = try plane.reserveRunStep(session: session)
        generation = reserved
        condition.lock()
        let alreadyClosed = closed || abortRequest != nil
        condition.unlock()
        if alreadyClosed {
            plane.finishRunStep(session: session, generation: reserved, code: .abortedByStopRequest, reason: "session_ended")
            throw AIDenial(code: .abortedByStopRequest, reason: "session_ended")
        }
        // 50Hz 的节拍是这条线程的本职：按用户交互的优先级排，别被系统的定时器合并拖成三四十毫秒一拍。
        // 优先级要在启动前设，线程跑起来之后再改内核不认（#271）
        let thread = Thread { [self] in run() }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    // MARK: AIIPCControlStream

    private static func appliedEntry(_ write: AIRunStepRequest.Write, applied: Bool) -> AIJSON {
        var entry = write.params.objectValue ?? [:]
        entry["applied"] = .bool(applied)
        return .object(entry)
    }

    /// 取下一帧，最多等 timeoutMs。返回 nil 表示流已经结束（最后一帧已经交出）。
    public func nextFrame(timeoutMs: Int) -> AIIPCControlFrame? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: Double(max(0, timeoutMs)) / 1000)
        while frames.isEmpty, !closed {
            if !condition.wait(until: deadline) { break }
        }
        return frames.isEmpty ? nil : frames.removeFirst()
    }

    /// 对端没了（会话结束）：立刻让控制面失能归零，不等引擎的下一拍。幂等。
    public func abort() {
        abort(AIDenial(code: .timeoutAutoDisabled, reason: "session_ended"))
    }

    func abort(_ denial: AIDenial) {
        condition.lock()
        let active = !closed
        if abortRequest == nil { abortRequest = denial }
        if active { abortInFlight += 1 }
        condition.unlock()
        guard active else { return }
        let earlier = plane.finishRunStep(session: session, generation: generation ?? 0, code: denial.code, reason: denial.reason)
        condition.lock()
        if let earlier { abortRequest = earlier }
        abortInFlight -= 1
        condition.broadcast()
        condition.unlock()
    }

    // MARK: 引擎线程

    private func run() {
        var cadence = AIRunStepCadence(startNanos: clock.now())
        var wasRunning = false
        while !step() {
            let running = phase == .running
            let due = cadence.nextDue(reset: running && !wasRunning, now: clock.now())
            wasRunning = running
            // 睡到下一拍的 due。这一拍晚了的话下一拍已经顺延到半个拍之后（见 AIRunStepCadence），不会无休眠地连发
            let now = clock.now()
            if due > now {
                clock.sleep(Double(due - now) / 1_000_000_000)
                // Windows 的休眠按整毫秒截断，会早醒不到 1 毫秒。补睡整一毫秒，宁可晚一点：这一拍不早于到期点，
                // 「相邻两拍至少隔半拍」在各个平台上都成立（#287）
                if due > clock.now() { clock.sleep(0.001) }
            }
        }
    }

    private func hasPendingAbort() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return abortRequest != nil
    }

    private func emit(_ result: AIJSON, final: Bool, failure: AIDenial? = nil) {
        condition.lock()
        sequence += 1
        var frame = result.objectValue ?? [:]
        frame["seq"] = .int(sequence)
        frames.append(AIIPCControlFrame(result: .object(frame), final: final, failure: failure))
        if final { closed = true }
        condition.broadcast()
        condition.unlock()
    }

    /// 走一拍。返回 true 表示试验已经收尾、最后一帧已经交出。每一拍都先看调用方与控制面的取消。
    private func step() -> Bool {
        // 不在此快照 abortRequest 传给 finish()：若 abort() 正执行 plane.finishRunStep()，
        // 必须由 finish() 等 abortInFlight 归零后再读最终归因，避免把先到的 halt/急停原因覆盖成 session_ended（#643）。
        if hasPendingAbort() { return finish(nil) }
        if let denial = plane.runStepCancellation(session: session, generation: generation ?? 0) { return finish(denial) }
        if let wrapUp = plane.runStepOwnerWrapUp(session: session, generation: generation ?? 0) {
            return finish(nil, endReason: wrapUp)
        }
        switch phase {
        case .preset:
            for write in request.presets {
                do {
                    _ = try plane.writeNT(write.params, session: session, duringRunStep: true, generation: generation ?? 0)
                    applied.append(Self.appliedEntry(write, applied: true))
                } catch let denial as AIDenial {
                    applied.append(Self.appliedEntry(write, applied: false))
                    return finish(denial)
                } catch {
                    applied.append(Self.appliedEntry(write, applied: false))
                    return finish(AIDenial(code: .internalError, reason: "internal_error"))
                }
            }
            // t=0 要写的阶跃先过一遍门：策略不许就别使能
            if let step = request.step {
                do { try plane.checkNTWrite(topic: step.topic) } catch let denial as AIDenial { return finish(denial) } catch {
                    return finish(AIDenial(code: .internalError, reason: "internal_error"))
                }
            }
            phase = .settle
            return false
        case .settle:
            settled += 1
            ticks += 1
            if settled > request.settleTicks { phase = .arm }
            // 等待也可能很长（2 秒）：这期间对端没了就别再使能
            return hasPendingAbort() ? finish(nil) : false
        case .arm:
            let lease: AILeaseGuard.Lease
            do {
                lease = try plane.armForRunStep(session: session, generation: generation ?? 0, mode: request.mode, duration: request.duration)
            } catch let denial as AIDenial {
                return finish(denial)
            } catch {
                return finish(AIDenial(code: .internalError, reason: "internal_error"))
            }
            leaseID = lease.id
            // 中止请求可能恰好插在使能之前：使能之后立刻再看一眼，不留一段没人管的使能
            if hasPendingAbort() { return finish(nil) }
            if let step = request.step {
                do {
                    _ = try plane.writeNT(step.params, session: session, duringRunStep: true, generation: generation ?? 0)
                    stepWritten = true
                } catch let denial as AIDenial {
                    return finish(denial)
                } catch {
                    return finish(AIDenial(code: .internalError, reason: "internal_error"))
                }
            }
            enabledNanos = clock.now()
            ticks = 0
            ticksWanted = AIRunStep.nominalTicks(forDuration: request.duration)
            nextProgressNanos = enabledNanos + Self.progressIntervalNanos
            phase = .running
            if let denial = sample(elapsed: 0) { return finish(denial) }
            return false
        case .running:
            if let wrapUp = plane.runStepOwnerWrapUp(session: session, generation: generation ?? 0) {
                return finish(nil, endReason: wrapUp)
            }
            if let denial = liveness() {
                // 存活检查期间插进了持有者自己的正常收尾：终帧按无错误码收尾，不能报成 lease_lost 或超时
                if let wrapUp = plane.runStepOwnerWrapUp(session: session, generation: generation ?? 0) {
                    return finish(nil, endReason: wrapUp)
                }
                return finish(denial)
            }
            if let input = request.input {
                do { try plane.applyRunStepInput(input, session: session, generation: generation ?? 0) } catch let denial as AIDenial {
                    // 存活检查之后插进持有者正常收尾：尾拍被拒，终帧仍按无错误码收尾（#495）
                    if let wrapUp = plane.runStepOwnerWrapUp(session: session, generation: generation ?? 0) {
                        return finish(nil, endReason: wrapUp)
                    }
                    return finish(denial)
                } catch {
                    return finish(AIDenial(code: .internalError, reason: "internal_error"))
                }
            }
            ticks += 1
            let now = clock.now()
            let elapsed = Double(now - enabledNanos) / 1_000_000_000
            // 按拍采样而不是按墙钟：节拍有抖动时采到的个数不受影响，t 记实际经过的时间
            if ticks % request.sampleIntervalTicks == 0, let denial = sample(elapsed: elapsed) { return finish(denial) }
            if now >= nextProgressNanos {
                nextProgressNanos += Self.progressIntervalNanos
                emit(["progress": ["elapsedS": .double(AIRunStep.rounded(elapsed)),
                                   "durationS": .double(request.duration),
                                   "samples": .int(Int64(series.sampleCount))]], final: false)
            }
            // 到点 = 名义拍数走完，不看墙钟。按墙钟收尾的话，被抢占而顺延到时长之后的拍（见 AIRunStepCadence）
            // 一拍都执行不到，样本数就随抖动变（#287）。顺延的拍照样执行、照样采样，t 记实际时刻；
            // 使能因此比请求时长多出顺延量，上界是租约的硬停点（时长加 1 秒）：拖过它，租约被收走，
            // 上面 liveness() 就让试验按租约到点失败收尾，不会再有下一拍
            if ticks >= ticksWanted { return finish(nil) }
            return false
        }
    }

    /// 每一拍的存活检查：租约还在不在、链路通不通、机器人有没有报急停、续约有没有被拒。
    private func liveness() -> AIDenial? {
        let leaseID = leaseID ?? -1
        let probe = plane.probe(leaseID: leaseID)
        if let renewal = plane.renewForRunStep(leaseID: leaseID, session: session, generation: generation ?? 0) {
            lateRenewals += 1
            return renewal
        }
        if !probe.leaseAlive {
            // 租约是被控制面收走的：说清楚它怎么结束的
            if let ending = probe.ending, ending.leaseID == leaseID, let code = ending.code {
                return AIDenial(code: code, reason: ending.reason)
            }
            return AIDenial(code: .timeoutAutoDisabled, reason: "lease_lost")
        }
        if probe.remoteEstop { return AIDenial(code: .blockedBySafetyGate, reason: "robot_reports_estop") }
        if !probe.connected { return AIDenial(code: .notConnected, reason: "robot_connection_lost") }
        return nil
    }

    private func sample(elapsed: TimeInterval) -> AIDenial? {
        let values = plane.latestNTValues(request.topics)
        let probe = plane.probe(leaseID: leaseID ?? -1)
        let axis0 = request.input.flatMap { plane.appliedAxis(slot: $0.slot) }
        series.append(time: elapsed, values: values, batteryVolts: probe.batteryVolts,
                      robotEnabled: probe.robotEnabled, axis0: axis0)
        guard series.encodedBytesUpperBound <= AIRunStep.maximumEncodedSeriesBytes else {
            return AIDenial(code: .exceededLimit, reason: "series_budget_exceeded")
        }
        return nil
    }

    /// 收尾。只允许一个线程走到这里；返回之前控制面已经失能归零，最后一帧已经入队。
    private func finish(_ failure: AIDenial?, endReason: String? = nil) -> Bool {
        condition.lock()
        if finishing || closed {
            condition.unlock()
            return true
        }
        // abort() 可能正在同步执行 plane.finishRunStep()；等它把控制面已登记的更早停止原因带回后再统一归因，
        // 全程不持 condition 锁跨 plane.queue，避免锁序反转（#643）。
        while abortInFlight > 0 {
            condition.wait()
        }
        if finishing || closed {
            condition.unlock()
            return true
        }
        finishing = true
        let abortDenial = abortRequest
        condition.unlock()

        // caller abort() 先于引擎线程清掉 runStepOwner 时，step() 侧捕获到的 run_step_not_active 只是次生现象，
        // 必须归因到触发本次收尾的 abortDenial（#643）；非中止路径的真实 run_step_not_active 保持原样。
        var effectiveFailure: AIDenial?
        if let failure, failure.reason != "run_step_not_active" {
            effectiveFailure = failure
        } else {
            effectiveFailure = abortDenial ?? failure
        }

        let elapsed = enabledNanos == 0 ? 0 : Double(clock.now() - enabledNanos) / 1_000_000_000
        // 先失能归零，再组报告：报告里记的是收尾那一刻的样子
        let cancellation = plane.finishRunStep(session: session, generation: generation ?? 0,
                                               code: effectiveFailure?.code,
                                               reason: effectiveFailure?.reason ?? endReason ?? "duration_elapsed")
        if let cancellation,
           effectiveFailure == nil || effectiveFailure?.reason == "run_step_not_active" || effectiveFailure == abortDenial {
            effectiveFailure = cancellation
        }
        // elapsedS 记实际经过的时间：顺延过的试验会比 durationS 长一点，如实报
        let outcome = AIRunStepReport.Outcome(request: request, series: series, applied: applied, stepWritten: stepWritten,
                                              ticks: ticks, elapsed: elapsed, failure: effectiveFailure,
                                              lateRenewals: lateRenewals, endReason: endReason)
        let report = AIRunStepReport.build(outcome)
        emit(report, final: true, failure: effectiveFailure?.withMissingInData)
        return true
    }
}
