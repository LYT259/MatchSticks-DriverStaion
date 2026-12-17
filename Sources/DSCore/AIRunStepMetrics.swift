import Foundation

// MARK: - run-step 的时间序列与指标（AI CLI Phase 2，ADR-0023）
//
// 值类型与纯函数，不碰套接字也不碰时钟。指标的定义写死在这里，ADR-0023 逐项照抄。
// 输入只有「时刻 + 取值」的序列：哪一路数据对得上哪个主题，由采样那一层决定。

public enum AIRunStep {
    /// 控制节拍：50Hz，每 20ms 一步。试验全程按这个节拍在宿主本地推进。
    public static let tickSeconds: TimeInterval = 0.02

    /// 采样主题数上限。
    public static let maximumTopics = 32
    /// 预置写入（含阶跃）的条数上限。
    public static let maximumPresetWrites = 32
    /// 一条序列里数值个数的上限：最后一帧要装下整条序列，而单行有 1 MiB 上限。
    public static let maximumSeriesValues = 30_000
    /// 给 IPC 信封、序号与错误字段留出余量；采样序列始终严格低于 1 MiB 行上限。
    public static let maximumEncodedSeriesBytes = AIIPC.defaultMaximumLineBytes - 4_096
    /// 采样间隔：1 到 50 拍（20ms 到 1s），必须是整拍。
    public static let sampleIntervalRange = 1...50
    /// 预置写入之后、使能之前留给参数生效、留给上一次的运动停下的等待：0 到 100 拍（2s），缺省 50 拍。
    public static let settleTicksRange = 0...100
    public static let defaultSettleTicks = 50
    /// 遥测列：每一拍都记，不占主题名额。
    public static let telemetryColumns = ["batteryVolts", "robotEnabled", "axis0"]

    /// 序列与指标里的数值保留到 1e-6：够调参看，也压得住最后一帧的大小。非有限值归零。
    public static func rounded(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let scaled = (value * 1_000_000).rounded() / 1_000_000
        return scaled == 0 ? 0 : scaled
    }

    /// 一次试验该走的拍数：从使能算起，按时长向上取整到整拍。时长不是整拍时，多出不满一拍的那一拍也算。
    /// 试验走到这么多拍就到点，不看墙钟（#287）。走整数纳秒，不踩 0.3 / 0.02 这类除法的浮点毛刺。
    public static func nominalTicks(forDuration duration: TimeInterval) -> Int {
        let tickNanos = (tickSeconds * 1_000_000_000).rounded()
        let durationNanos = (max(0, duration.isFinite ? duration : 0) * 1_000_000_000).rounded()
        return Int((UInt64(durationNanos) + UInt64(tickNanos) - 1) / UInt64(tickNanos))
    }

    /// 一条请求要占多少个数值位：样本数 × 列数。多算一拍，容纳使能后到结束之间多出的那一行。
    public static func seriesValueCount(duration: TimeInterval, sampleIntervalTicks: Int, topicCount: Int) -> Int {
        let ticksPerSecond = Int((1 / tickSeconds).rounded())
        let samples = Int((max(0, duration) * Double(ticksPerSecond)).rounded(.up)) / max(1, sampleIntervalTicks) + 2
        return samples * (topicCount + telemetryColumns.count)
    }
}

/// 一条试验的时间序列，按列存。t 是相对使能时刻的秒数。
public struct AISampleSeries: Sendable {
    public let topics: [String]
    public let sampleIntervalTicks: Int
    public private(set) var times: [Double] = []
    /// [主题][样本]
    public private(set) var topicValues: [[AIJSON]]
    public private(set) var batteryVolts: [AIJSON] = []
    public private(set) var robotEnabled: [AIJSON] = []
    public private(set) var axis0: [AIJSON] = []
    /// 当前序列 JSON 的保守字节上界，采样时不用反复编码整条历史。
    public private(set) var encodedBytesUpperBound = 0

    public init(topics: [String], sampleIntervalTicks: Int) {
        self.topics = topics
        self.sampleIntervalTicks = sampleIntervalTicks
        topicValues = Array(repeating: [], count: topics.count)
        encodedBytesUpperBound = AIJSON.encodeToString(json()).utf8.count
    }

    public var sampleCount: Int { times.count }
    public var columnCount: Int { topics.count + AIRunStep.telemetryColumns.count }
    public var valueCount: Int { sampleCount * columnCount }

    /// 追加一行。values 与 topics 一一对应，取不到的给 .null。
    public mutating func append(time: Double, values: [AIJSON], batteryVolts voltage: Double?,
                                robotEnabled enabled: Bool, axis0 axis: Double?) {
        let rowIndex = times.count
        times.append(AIRunStep.rounded(time))
        for index in topics.indices {
            topicValues[index].append(index < values.count ? values[index] : .null)
        }
        batteryVolts.append(voltage.map { .double(AIRunStep.rounded($0)) } ?? .null)
        robotEnabled.append(.bool(enabled))
        axis0.append(axis.map { .double(AIRunStep.rounded($0)) } ?? .null)
        var row: [AIJSON] = [.double(times[rowIndex]), batteryVolts[rowIndex], robotEnabled[rowIndex], axis0[rowIndex]]
        for index in topics.indices { row.append(topicValues[index][rowIndex]) }
        encodedBytesUpperBound += row.reduce(0) { $0 + AIJSON.encodeToString($1).utf8.count + 1 }
    }

    /// 某一列的数值视图：.double 与 .int 算数，其余（含 .null）是 nil。
    public func numbers(column name: String) -> [Double?] {
        mapNumbers(values(column: name))
    }

    public func values(column name: String) -> [AIJSON] {
        switch name {
        case "batteryVolts": return batteryVolts
        case "robotEnabled": return robotEnabled
        case "axis0": return axis0
        default:
            guard let index = topics.firstIndex(of: name) else { return [] }
            return topicValues[index]
        }
    }

    /// 全部列名，顺序与 json 一致。
    public var columnNames: [String] { ["t"] + topics + AIRunStep.telemetryColumns }

    public func json() -> AIJSON {
        var object: [String: AIJSON] = [
            "sampleIntervalTicks": .int(Int64(sampleIntervalTicks)),
            "columns": .array(columnNames.map(AIJSON.string)),
            "samples": .int(Int64(sampleCount)),
            "t": .array(times.map { .double($0) }),
            "batteryVolts": .array(batteryVolts),
            "robotEnabled": .array(robotEnabled),
            "axis0": .array(axis0),
        ]
        for (index, topic) in topics.enumerated() { object[topic] = .array(topicValues[index]) }
        return .object(object)
    }

    private func mapNumbers(_ values: [AIJSON]) -> [Double?] {
        values.map { value in
            switch value {
            case .double(let number): return number.isFinite ? number : nil
            case .int(let number): return Double(number)
            default: return nil
            }
        }
    }
}

/// 指标。阶跃响应只看一路被控量对一个恒定设定值；逐列统计对每一路数值列都算。
public enum AIRunStepMetrics {
    private static func nullable(_ value: Double?) -> AIJSON {
        value.map { .double(AIRunStep.rounded($0)) } ?? .null
    }

    /// 阶跃响应指标。setpoint 是恒定设定值，起点取第一个有效样本。
    public static func stepResponse(times: [Double], values: [Double?], setpoint: Double) -> AIJSON {
        let samples = zip(times, values).compactMap { time, value -> (t: Double, y: Double)? in
            guard let value else { return nil }
            return (time, value)
        }
        guard let first = samples.first, let last = samples.last else {
            return ["available": false, "reason": "no_samples"]
        }
        var object: [String: AIJSON] = [
            "available": true,
            "setpoint": .double(AIRunStep.rounded(setpoint)),
            "initialValue": .double(AIRunStep.rounded(first.y)),
            "finalValue": .double(AIRunStep.rounded(last.y)),
            "samples": .int(Int64(samples.count)),
        ]
        let stepSize = setpoint - first.y
        object["stepSize"] = .double(AIRunStep.rounded(stepSize))
        guard abs(stepSize) > 1e-9 else {
            object["reason"] = "zero_step"
            return .object(object)
        }
        func progress(_ y: Double) -> Double { (y - first.y) / stepSize }
        let t10 = samples.first { progress($0.y) >= 0.1 }?.t
        let t90 = samples.first { progress($0.y) >= 0.9 }?.t
        // 峰值取阶跃方向上走得最远的那个样本：下调的阶跃看谷值，否则峰值永远是起点
        let downward = stepSize < 0
        var peak = samples[0]
        for sample in samples.dropFirst() {
            if downward ? sample.y < peak.y : sample.y > peak.y { peak = sample }
        }
        let overshoot = max(0, progress(peak.y) - 1) * 100
        // ±2% 带：最后一次出带之后才算稳住；最后一个样本还在带外就是没稳住
        let band = 0.02 * abs(stepSize)
        var lastOutside: Int?
        for (index, sample) in samples.enumerated() where abs(sample.y - setpoint) > band { lastOutside = index }
        var settling: Double?
        if let lastOutside {
            if lastOutside + 1 < samples.count { settling = samples[lastOutside + 1].t }
        } else {
            settling = 0
        }
        // 稳态窗口：全程的最后 min(1s, 20% 时长)，至少一个样本
        let window = min(1, 0.2 * max(0, last.t - first.t))
        let tail = samples.filter { $0.t >= last.t - window }
        let steady = tail.isEmpty ? [last] : tail
        let mean = steady.reduce(0) { $0 + $1.y } / Double(steady.count)
        object["riseTimeS"] = nullable(t10.flatMap { a in t90.map { $0 - a } })
        object["timeTo90PercentS"] = nullable(t90)
        object["peak"] = .double(AIRunStep.rounded(peak.y))
        object["peakTimeS"] = nullable(peak.t)
        object["overshootPercent"] = .double(AIRunStep.rounded(overshoot))
        object["settlingTimeS"] = nullable(settling)
        object["steadyStateWindowS"] = .double(AIRunStep.rounded(window))
        object["steadyStateError"] = .double(AIRunStep.rounded(mean - setpoint))
        object["steadyStateErrorAbs"] = .double(AIRunStep.rounded(steady.reduce(0) { $0 + abs($1.y - setpoint) } / Double(steady.count)))
        return .object(object)
    }

    /// 一路数值列的统计。delta 与 rate 只在首尾都有有效样本时给。
    public static func statistics(times: [Double], values: [Double?]) -> AIJSON {
        let samples = zip(times, values).compactMap { time, value -> (t: Double, y: Double)? in
            guard let value else { return nil }
            return (time, value)
        }
        guard let first = samples.first, let last = samples.last else {
            return ["available": false, "reason": "no_samples", "missing": .int(Int64(values.count))]
        }
        let sum = samples.reduce(0) { $0 + $1.y }
        let mean = sum / Double(samples.count)
        let variance = samples.reduce(0) { $0 + ($1.y - mean) * ($1.y - mean) } / Double(samples.count)
        var object: [String: AIJSON] = [
            "available": true,
            "count": .int(Int64(samples.count)),
            "missing": .int(Int64(max(0, values.count - samples.count))),
            "min": .double(AIRunStep.rounded(samples.map(\.y).min() ?? mean)),
            "max": .double(AIRunStep.rounded(samples.map(\.y).max() ?? mean)),
            "mean": .double(AIRunStep.rounded(mean)),
            "std": .double(AIRunStep.rounded(variance.squareRoot())),
            "first": .double(AIRunStep.rounded(first.y)),
            "last": .double(AIRunStep.rounded(last.y)),
        ]
        let delta = last.y - first.y
        object["delta"] = .double(AIRunStep.rounded(delta))
        object["rate"] = last.t > first.t ? .double(AIRunStep.rounded(delta / (last.t - first.t))) : .null
        return .object(object)
    }
}
