import Foundation

// MARK: - 调参仿真的被控对象（AI CLI Phase 2，ADR-0023）
//
// 纯数学、定步长、可注入种子：同一种子、同一串控制输入，在三个平台上算出逐位相同的曲线。
// 不碰套接字。把它们接到 UDP 应答与 NT4 上的运行时在 AISimRobot。
//
// 两个被控对象对应红皮书点名的两样调参任务：
// - PID：机构是一阶惯性，机器人代码里跑一个位置式 PID，增益与设定值从 NT4 读。只有比例项时有静差，
//   加积分能消静差但可能超调——调参闭环要看的几件事都齐全。
// - 视觉：目标沿圆周运动，相机流水线带缓冲、曝光与丢帧。位姿误差拆成「估计误差」（噪声与模糊）
//   与「跟踪误差」（再多一项延迟造成的滞后），排查时能分清是噪声问题还是延迟问题。

/// 可复现的伪随机数：splitmix64。同一种子得到同一串数，与平台、标准库版本无关。
public struct AISimRandom: Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    /// [0, 1)。
    public mutating func unit() -> Double {
        Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }

    /// 标准正态（Box–Muller）。
    public mutating func normal() -> Double {
        let u1 = max(unit(), 1e-12)
        let u2 = unit()
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }
}

// MARK: PID

/// 一阶惯性机构 + 机器人代码里的位置式 PID。定步长 20ms。
public struct AISimPIDPlant: Sendable, Equatable {
    public static let dt: TimeInterval = 0.02

    /// 机构常数（暂定值，见 ADR-0023）。不是任何真实机构的参数。
    public struct Config: Sendable, Equatable {
        /// 执行器到被控量的静态增益 k
        public var plantGain = 1.0
        /// 机构的一阶惯性时间常数 τ，秒
        public var timeConstant = 0.25
        /// 量测噪声标准差；0 表示量测没有噪声
        public var measurementNoise = 0.0
        /// 摇杆轴作为外部扰动加到机构输入上的增益
        public var inputGain = 0.5
        /// 积分项的限幅（抗饱和），与输出同量纲
        public var integralLimit = 1.0

        public init() {}
    }

    public struct Gains: Sendable, Equatable {
        public var kP = 0.0
        public var kI = 0.0
        public var kD = 0.0
        public init(kP: Double = 0, kI: Double = 0, kD: Double = 0) {
            self.kP = kP
            self.kI = kI
            self.kD = kD
        }
    }

    public var config = Config()
    public var gains = Gains()
    /// 设定值 r
    public var setpoint = 0.0
    /// 被控量 y（无噪声的真值）
    public private(set) var measurement = 0.0
    /// 机器人代码算出并输出的控制量 u，已限幅到 ±1
    public private(set) var output = 0.0
    public private(set) var integral = 0.0
    /// 机器人代码看到的误差（按带噪量测算）
    public private(set) var error = 0.0
    /// 机器人代码看到的摇杆轴
    public private(set) var axis = 0.0
    private var previousMeasured: Double?

    public init() {}

    /// 走一步。失能时机器人代码不跑，积分清零，输出为 0，机构按同一时间常数自己滑行回零。
    public mutating func step(enabled: Bool, teleop: Bool, axis0: Double, random: inout AISimRandom) {
        let dt = AISimPIDPlant.dt
        if enabled {
            let noise = config.measurementNoise > 0 ? random.normal() * config.measurementNoise : 0
            let measured = measurement + noise
            error = setpoint - measured
            let integralTerm = AIPolicy.clampAxis(integral + gains.kI * error * dt, magnitude: config.integralLimit)
            integral = integralTerm
            // 微分项对量测求导，设定值阶跃不会给出一个微分冲击
            let derivative = previousMeasured.map { gains.kD * -(measured - $0) / dt } ?? 0
            output = AIPolicy.clampAxis(gains.kP * error + integralTerm + derivative, magnitude: 1)
            previousMeasured = measured
            axis = teleop ? AIPolicy.clampAxis(axis0, magnitude: 1) : 0
        } else {
            integral = 0
            output = 0
            error = 0
            axis = 0
            previousMeasured = nil
        }
        // 机构：一阶惯性，按精确指数更新，步长再大也不会数值发散
        let drive = config.plantGain * (output + axis * config.inputGain)
        let decay = 1 - exp(-dt / config.timeConstant)
        measurement += (drive - measurement) * decay
        if abs(measurement) < 1e-15 { measurement = 0 }
    }

    /// 只有比例项时被控量的终值：kP·r / (1 + kP)（k = 1）。静差由此而来。
    public static func proportionalSteadyState(kP: Double, setpoint: Double, plantGain: Double) -> Double {
        plantGain * kP * setpoint / (1 + plantGain * kP)
    }
}

// MARK: 视觉

/// 沿圆周运动的目标 + 带缓冲、曝光与丢帧的相机流水线。定步长 20ms。
public struct AISimVisionTracker: Sendable, Equatable {
    public static let dt: TimeInterval = 0.02

    /// 相机与算法常数（暂定值，见 ADR-0023）。
    public struct Config: Sendable, Equatable {
        /// 读出与传输的固定耗时，毫秒
        public var readoutMs = 5.0
        /// 相机行频上限，帧每秒
        public var maximumFrameRate = 60.0
        /// 量测噪声标准差 = noiseGain / sqrt(曝光毫秒)
        public var noiseGain = 0.05
        /// 运动模糊：每毫秒曝光、每 rad/s 角速度造成的滞后，米
        public var blurGain = 0.002
        /// 目标圆周半径，米
        public var radius = 1.0
        /// CPU 负载高于这个值开始丢帧，到 1.0 时丢帧概率 1
        public var dropLoadThreshold = 0.5

        public init() {}
    }

    /// 可调参数，对应机器人侧 NT4 主题。
    public struct Parameters: Sendable, Equatable {
        /// 流水线缓冲的帧数：1...8。越多延迟越大
        public var queueDepth = 3
        /// 曝光，毫秒：0.1...40。越长越亮（噪声小）但越拖沓（延迟与模糊）
        public var exposureMs = 10.0
        /// CPU 负载：0...1。高到一定程度开始丢帧
        public var cpuLoad = 0.2
        /// 目标角速度，rad/s：0...5
        public var targetSpeed = 0.8

        public init() {}
    }

    public static let queueDepthRange = 1...8
    public static let exposureRange = 0.1...40.0
    public static let cpuLoadRange = 0.0...1.0
    public static let targetSpeedRange = 0.0...5.0

    public struct Estimate: Sendable, Equatable {
        public var x = 0.0
        public var y = 0.0
        public var yaw = 0.0
        /// 这一帧从采集到送出经过了多少毫秒
        public var latencyMs = 0.0
        /// 采集那一刻的真值角（不是估计出来的偏航角）
        public var captureAngle = 0.0
        public var sequence: Int64 = 0
    }

    public var config = Config()
    public var parameters = Parameters()
    public private(set) var angle = 0.0
    public private(set) var elapsed: TimeInterval = 0
    /// 流水线里排着的一帧：采集时刻与当时拍到的位姿。
    public struct Frame: Sendable, Equatable {
        public var capturedAt: TimeInterval
        /// 采集那一刻的真值角，算估计误差时用
        public var truthAngle: Double
        public var x: Double
        public var y: Double
        public var yaw: Double
    }

    /// 流水线里排着的帧
    private var queue: [Frame] = []
    private var sinceFrame: TimeInterval = 0
    public private(set) var estimate = Estimate()
    /// 有没有拿到过至少一帧估计
    public private(set) var hasEstimate = false
    public private(set) var framesCaptured: Int64 = 0
    public private(set) var droppedFrames: Int64 = 0
    public private(set) var framePeriod: TimeInterval = 0

    public init() {}

    /// 当前参数下的帧周期，秒。
    public var currentFramePeriod: TimeInterval {
        max(1 / config.maximumFrameRate, (parameters.exposureMs + config.readoutMs) / 1000)
    }

    /// 当前 CPU 负载下的丢帧概率。
    public var dropProbability: Double {
        AIPolicy.clampAxis((parameters.cpuLoad - config.dropLoadThreshold) / max(1 - config.dropLoadThreshold, 1e-9),
                           magnitude: 1)
    }

    /// 画一帧的噪声标准差。
    public var noiseSigma: Double {
        config.noiseGain / parameters.exposureMs.squareRoot()
    }

    public var targetX: Double { config.radius * cos(angle) }
    public var targetY: Double { config.radius * sin(angle) }
    public var targetYaw: Double { angle }

    /// 走一步。目标一直在动；相机按帧周期采集，采集到的帧在缓冲里排一轮才送出估计。
    public mutating func step(enabled: Bool, random: inout AISimRandom) {
        let dt = AISimVisionTracker.dt
        elapsed += dt
        angle += parameters.targetSpeed * dt
        if angle > 2 * Double.pi { angle -= 2 * Double.pi }
        guard enabled else {
            // 失能时相机不流水线：缓冲清空，估计保持最后一帧
            queue.removeAll()
            sinceFrame = 0
            framePeriod = currentFramePeriod
            return
        }
        framePeriod = currentFramePeriod
        sinceFrame += dt
        while sinceFrame >= framePeriod {
            sinceFrame -= framePeriod
            capture(at: elapsed - sinceFrame, random: &random)
        }
    }

    private mutating func capture(at capturedAt: TimeInterval, random: inout AISimRandom) {
        if random.unit() < dropProbability {
            droppedFrames += 1
            return
        }
        framesCaptured += 1
        let speed = parameters.targetSpeed
        let blur = config.blurGain * parameters.exposureMs * speed
        let sigma = noiseSigma
        let capturedAngle = angle - speed * sinceFrame
        let truthX = config.radius * cos(capturedAngle)
        let truthY = config.radius * sin(capturedAngle)
        // 模糊是朝运动反方向的偏移（曝光期间目标在动），噪声各向独立
        let blurredX = truthX - blur * sin(capturedAngle)
        let blurredY = truthY + blur * cos(capturedAngle)
        let noisyX = sigma > 0 ? blurredX + random.normal() * sigma : blurredX
        let noisyY = sigma > 0 ? blurredY + random.normal() * sigma : blurredY
        let noisyYaw = sigma > 0 ? capturedAngle + random.normal() * sigma * 0.5 : capturedAngle
        queue.append(Frame(capturedAt: capturedAt, truthAngle: capturedAngle, x: noisyX, y: noisyY, yaw: noisyYaw))
        if queue.count >= parameters.queueDepth {
            let frame = queue.removeFirst()
            estimate = Estimate(x: frame.x, y: frame.y, yaw: frame.yaw,
                                latencyMs: max(0, elapsed - frame.capturedAt) * 1000,
                                captureAngle: frame.truthAngle, sequence: estimate.sequence + 1)
            hasEstimate = true
        }
    }

    /// 估计与「采集那一刻的真值」的差：只含噪声与模糊。
    public var estimateError: Double {
        guard hasEstimate else { return 0 }
        let truthX = config.radius * cos(estimate.captureAngle)
        let truthY = config.radius * sin(estimate.captureAngle)
        return ((estimate.x - truthX) * (estimate.x - truthX) + (estimate.y - truthY) * (estimate.y - truthY)).squareRoot()
    }

    /// 估计与「此刻真值」的差：噪声、模糊，再加延迟造成的滞后。
    public var trackingError: Double {
        guard hasEstimate else { return 0 }
        let dx = estimate.x - targetX
        let dy = estimate.y - targetY
        return (dx * dx + dy * dy).squareRoot()
    }
}

// MARK: 主题表

/// 仿真里机器人代码订阅的调参参数与发布的信号。名字固定，AI 照着它读写。
public enum AISimTopics {
    public static let kp = "/Tuning/kP"
    public static let ki = "/Tuning/kI"
    public static let kd = "/Tuning/kD"
    public static let setpoint = "/Tuning/setpoint"
    public static let measurement = "/Tuning/measurement"
    public static let output = "/Tuning/output"
    public static let error = "/Tuning/error"
    public static let axis = "/Tuning/axis0"

    public static let queueDepth = "/Vision/queueDepth"
    public static let exposureMs = "/Vision/exposureMs"
    public static let cpuLoad = "/Vision/cpuLoad"
    public static let targetSpeed = "/Vision/targetSpeed"
    public static let targetX = "/Vision/targetX"
    public static let targetY = "/Vision/targetY"
    public static let targetYaw = "/Vision/targetYaw"
    public static let estimateX = "/Vision/estimateX"
    public static let estimateY = "/Vision/estimateY"
    public static let estimateYaw = "/Vision/estimateYaw"
    public static let latencyMs = "/Vision/latencyMs"
    public static let frameCount = "/Vision/framesCaptured"
    public static let droppedFrames = "/Vision/droppedFrames"
    public static let fps = "/Vision/fps"
    public static let estimateError = "/Vision/estimateError"
    public static let trackingError = "/Vision/trackingError"

    /// 某一类被控对象的全部主题：先参数，后信号。
    public static func all(for kind: AISimPlantKind) -> [String] {
        switch kind {
        case .pid:
            return [kp, ki, kd, setpoint, measurement, output, error, axis]
        case .vision:
            return [queueDepth, exposureMs, cpuLoad, targetSpeed, targetX, targetY, targetYaw, estimateX, estimateY,
                    estimateYaw, latencyMs, frameCount, droppedFrames, fps, estimateError, trackingError]
        }
    }
}

public enum AISimPlantKind: String, Sendable, CaseIterable {
    case pid
    case vision

    public var summary: String {
        switch self {
        case .pid: return "A first-order mechanism driven by a PID controller running in simulated robot code."
        case .vision: return "A target moving on a circle seen through a camera pipeline with buffering, exposure and frame drops."
        }
    }
}

/// 被控对象加上它的参数表：每一步读进控制状态，走一步，交出一批要发布的主题值。
public struct AISimTuningModel: Sendable {
    public let kind: AISimPlantKind
    public let seed: UInt64
    public private(set) var pid = AISimPIDPlant()
    public private(set) var vision = AISimVisionTracker()
    private var random: AISimRandom

    /// 初始增益：只有比例项、增益 1，静差一半。调参闭环从这里起步。
    public static let initialGains = AISimPIDPlant.Gains(kP: 1, kI: 0, kD: 0)

    public init(kind: AISimPlantKind, seed: UInt64) {
        self.kind = kind
        self.seed = seed
        random = AISimRandom(seed: seed)
        pid.gains = AISimTuningModel.initialGains
        pid.config.measurementNoise = 0.002
    }

    /// 走过的步数（每步 20ms）。
    public var stepCount: Int { Int(steps) }
    private var steps: Int64 = 0

    public mutating func step(enabled: Bool, teleop: Bool, axis0: Double) {
        steps += 1
        switch kind {
        case .pid: pid.step(enabled: enabled, teleop: teleop, axis0: axis0, random: &random)
        case .vision: vision.step(enabled: enabled, random: &random)
        }
    }

    /// 机器人代码收下了一个参数。类型对不上、值不在合法范围内的一律不收，返回 false。
    public mutating func write(topic: String, _ value: NT4Server.NT4Value) -> Bool {
        func finite(_ number: Double?) -> Double? {
            guard let number, number.isFinite else { return nil }
            return number
        }
        func closed(_ number: Double, _ range: ClosedRange<Double>) -> Double? {
            range.contains(number) ? number : nil
        }
        switch (kind, topic) {
        case (.pid, AISimTopics.kp):
            guard let v = finite(double(value)), let v = closed(v, 0...100) else { return false }
            pid.gains.kP = v
        case (.pid, AISimTopics.ki):
            guard let v = finite(double(value)), let v = closed(v, 0...500) else { return false }
            pid.gains.kI = v
        case (.pid, AISimTopics.kd):
            guard let v = finite(double(value)), let v = closed(v, 0...100) else { return false }
            pid.gains.kD = v
        case (.pid, AISimTopics.setpoint):
            guard let v = finite(double(value)), let v = closed(v, -2...2) else { return false }
            pid.setpoint = v
        case (.vision, AISimTopics.queueDepth):
            guard let v = int(value), AISimVisionTracker.queueDepthRange.contains(Int(v)) else { return false }
            vision.parameters.queueDepth = Int(v)
        case (.vision, AISimTopics.exposureMs):
            guard let v = finite(double(value)), let v = closed(v, AISimVisionTracker.exposureRange) else { return false }
            vision.parameters.exposureMs = v
        case (.vision, AISimTopics.cpuLoad):
            guard let v = finite(double(value)), let v = closed(v, AISimVisionTracker.cpuLoadRange) else { return false }
            vision.parameters.cpuLoad = v
        case (.vision, AISimTopics.targetSpeed):
            guard let v = finite(double(value)), let v = closed(v, AISimVisionTracker.targetSpeedRange) else { return false }
            vision.parameters.targetSpeed = v
        default:
            return false
        }
        return true
    }

    /// 当前全部主题值。每一步都整表交出：NT4Server 不缓存取值，晚订阅的客户端要靠持续发布才看得到。
    public func values() -> [(topic: String, value: NT4Server.NT4Value)] {
        switch kind {
        case .pid:
            return [
                (AISimTopics.kp, .double(pid.gains.kP)), (AISimTopics.ki, .double(pid.gains.kI)),
                (AISimTopics.kd, .double(pid.gains.kD)), (AISimTopics.setpoint, .double(pid.setpoint)),
                (AISimTopics.measurement, .double(pid.measurement)), (AISimTopics.output, .double(pid.output)),
                (AISimTopics.error, .double(pid.error)), (AISimTopics.axis, .double(pid.axis)),
            ]
        case .vision:
            return [
                (AISimTopics.queueDepth, .int(Int64(vision.parameters.queueDepth))),
                (AISimTopics.exposureMs, .double(vision.parameters.exposureMs)),
                (AISimTopics.cpuLoad, .double(vision.parameters.cpuLoad)),
                (AISimTopics.targetSpeed, .double(vision.parameters.targetSpeed)),
                (AISimTopics.targetX, .double(vision.targetX)), (AISimTopics.targetY, .double(vision.targetY)),
                (AISimTopics.targetYaw, .double(vision.targetYaw)),
                (AISimTopics.estimateX, .double(vision.estimate.x)), (AISimTopics.estimateY, .double(vision.estimate.y)),
                (AISimTopics.estimateYaw, .double(vision.estimate.yaw)),
                (AISimTopics.latencyMs, .double(vision.estimate.latencyMs)),
                (AISimTopics.frameCount, .int(vision.framesCaptured)), (AISimTopics.droppedFrames, .int(vision.droppedFrames)),
                (AISimTopics.fps, .double(vision.framePeriod > 0 ? 1 / vision.framePeriod : 0)),
                (AISimTopics.estimateError, .double(vision.estimateError)),
                (AISimTopics.trackingError, .double(vision.trackingError)),
            ]
        }
    }

    /// 某一类被控对象的全部主题及其公告类型（NT4 的类型名），顺序与 all(for:) 一致。
    public static func topicTypes(kind: AISimPlantKind) -> [(topic: String, type: String)] {
        AISimTopics.all(for: kind).map { topic in (topic: topic, type: declaredType(of: topic)) }
    }

    /// 一个主题的公告类型：缓冲深度与两个计数器是 int，其余都是 double。
    public static func declaredType(of topic: String) -> String {
        switch topic {
        case AISimTopics.queueDepth, AISimTopics.frameCount, AISimTopics.droppedFrames: return "int"
        default: return "double"
        }
    }

    private func double(_ value: NT4Server.NT4Value) -> Double? {
        switch value {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }

    private func int(_ value: NT4Server.NT4Value) -> Int64? {
        switch value {
        case .int(let v): return v
        case .double(let v) where v == v.rounded() && v.isFinite && abs(v) < 1e9: return Int64(v)
        default: return nil
        }
    }
}
