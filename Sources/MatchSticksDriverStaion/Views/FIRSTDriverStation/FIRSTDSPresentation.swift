import SwiftUI
import DSCore

/// FIRST Driver Station 各读数的取值与格式（纯函数，便于单测）。
///
/// 文字一律用官方文案表里的写法：模式名是 TeleOperated / Autonomous / Utility，
/// 状态卡两行，例如 No Radio + Connection。
enum FIRSTDSReadout {
    // MARK: 状态卡

    /// 状态卡显示的是哪一种局面。先后顺序即优先级：急停最高，其次看门狗、欠压、链路、程序。
    enum Condition: Equatable {
        case emergencyStopped, robotEStopped, watchdog, brownedOut
        case noRadio, noRobot, noCommunication, udpError, noRobotCode, waitingForRobotCode
        case running(NIMode, enabled: Bool)
    }

    /// 未连接时：路由器通但机器人不应答是 No Robot，路由器不通是 No Radio。
    static func condition(estop: Bool, remoteEstop: Bool, watchdogHealthy: Bool, brownout: Bool,
                          connected: Bool, radioReachable: Bool,
                          hasCode: Bool, codeStarting: Bool, enabled: Bool, robotEnabled: Bool,
                          mode: NIMode) -> Condition {
        if estop { return .emergencyStopped }
        if remoteEstop { return .robotEStopped }
        if !watchdogHealthy { return .watchdog }
        if brownout { return .brownedOut }
        if !connected { return radioReachable ? .noRobot : .noRadio }
        if !hasCode { return codeStarting ? .waitingForRobotCode : .noRobotCode }
        return .running(mode, enabled: enabled && robotEnabled)
    }

    /// 状态卡的两行。
    static func stateLines(for condition: Condition) -> (mode: String, state: String) {
        switch condition {
        case .emergencyStopped: return ("Emergency", "Stopped")
        case .robotEStopped: return ("Robot", "E-Stopped")
        case .watchdog: return ("Watchdog", "Not Fed")
        case .brownedOut: return ("Browned Out", "")
        case .noRadio: return ("No Radio", "Connection")
        case .noRobot: return ("No Robot", "Connection")
        case .noCommunication: return ("No Robot", "Communication")
        case .udpError: return ("UDP Error", "")
        case .noRobotCode: return ("No Robot Code", "")
        case .waitingForRobotCode: return ("Waiting For", "Robot Code")
        case .running(let mode, let enabled): return (modeName(mode), enabled ? "Enabled" : "Disabled")
        }
    }

    /// 模式名的官方写法：Utility 就是 NI 的 Test 模式。
    static func modeName(_ mode: NIMode) -> String {
        switch mode {
        case .teleoperated: return "TeleOperated"
        case .autonomous: return "Autonomous"
        case .test: return "Utility"
        }
    }

    // MARK: 计时器与电压

    /// 计时器：分:秒。练习赛进行中是当前阶段剩余时间；否则已使能时是已使能时间；都没有是 0:00。
    static func timerText(practiceRemaining: TimeInterval?, enabledElapsed: TimeInterval?) -> String {
        let seconds: TimeInterval
        if let remaining = practiceRemaining {
            seconds = remaining.rounded(.up)
        } else if let elapsed = enabledElapsed {
            seconds = elapsed.rounded(.down)
        } else {
            seconds = 0
        }
        let total = max(0, Int(seconds.isFinite ? seconds : 0))
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }

    /// 电压：两位小数加 V，数字占六格（不足时前面补一个空格，官方未连接时显示「 0.00V」）。
    static func voltage(_ volts: Float?, connected: Bool) -> String {
        guard connected, let volts, volts.isFinite else { return " 0.00V" }
        return String(format: "%6.2fV", Double(volts))
    }

    /// Reporting 沿用整数百分数。只有经过有限值检查、限幅的读数才转整数。
    static func canLines(bus0: RobotCANUtilization?) -> [String] {
        let first = bus0.map { String(Int($0.percent.rounded())) } ?? "-"
        return ["CAN: 0: \(first)   1: -   2: -", "      3: -   4: -"]
    }

    /// Reporting 页的 DS 两行：本机电池、CPU、内存。
    static func dsLines(batteryPercent: Int?, cpuPercent: Double?, memoryUsedPercent: Double?) -> [String] {
        let battery = batteryPercent.map { "\($0)%" } ?? "N/A"
        let cpu = cpuPercent.map { "\(Int($0.rounded()))%" } ?? "N/A"
        let memory = memoryUsedPercent.map { "\(Int($0.rounded()))%" } ?? "N/A"
        return ["DS:  BATT: \(battery) CPU: \(cpu)", "     MEM: \(memory)"]
    }

    /// 本机内存占用百分比。
    static func memoryUsedPercent(totalBytes: UInt64?, usedBytes: UInt64?) -> Double? {
        guard let totalBytes, let usedBytes, totalBytes > 0 else { return nil }
        return Double(usedBytes) / Double(totalBytes) * 100
    }

    // MARK: 下拉框与坐标轴

    /// OpMode 的文字色：取它自带的颜色。
    static func color(argb: UInt32) -> Color {
        Color(sRGBHex: argb & 0xFFFFFF)
    }

    /// 联盟站位的官方写法：Red 1 … Blue 3。
    static func stationLabel(_ station: AllianceStation) -> String {
        switch station {
        case .red1: return "Red 1"
        case .red2: return "Red 2"
        case .red3: return "Red 3"
        case .blue1: return "Blue 1"
        case .blue2: return "Blue 2"
        case .blue3: return "Blue 3"
        }
    }

    /// 坐标轴刻度值：自下而上 0…16（每格 1.6）与 0…100（每格 10），下标 0 是最底下那一格。
    /// 整数不带小数（官方写法 16、8、0）。
    static let batteryAxisValues: [Double] = (0...10).map { Double($0) * 1.6 }
    static let percentAxisValues: [Double] = stride(from: 0.0, through: 100.0, by: 10.0).map { $0 }

    static func axisText(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// 把一组样本按索引铺满给定宽度（最后一个样本在最右），返回折线的点；不足两个点返回空。
    static func polyline<S: Sequence>(_ values: S, in rect: CGRect, range: ClosedRange<Double>) -> [CGPoint]
    where S.Element: BinaryFloatingPoint {
        let array = Array(values)
        guard array.count >= 2, range.upperBound > range.lowerBound else { return [] }
        return array.enumerated().map { index, value in
            let x = rect.minX + CGFloat(index) / CGFloat(array.count - 1) * rect.width
            let clamped = min(max(Double(value), range.lowerBound), range.upperBound)
            let y = rect.maxY - CGFloat((clamped - range.lowerBound) / (range.upperBound - range.lowerBound)) * rect.height
            return CGPoint(x: x, y: y)
        }
    }
}

extension Path {
    /// 折线（按给定顺序连起来，不闭合）。
    init(polyline points: [CGPoint]) {
        self.init()
        addLines(points)
    }

    /// 一条线段。
    init(from: CGPoint, to: CGPoint) {
        self.init()
        move(to: from)
        addLine(to: to)
    }
}
