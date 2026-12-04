import SwiftUI
import DSCore

/// FIRST Driver Station 主界面各读数的取值与格式（纯函数，便于单测）。
enum FIRSTDSReadout {
    /// 状态框的两行：第一行模式名，第二行 Enabled / Disabled / E-Stopped（官方写法）。
    static func stateLines(mode: NIMode, enabled: Bool, estop: Bool) -> (mode: String, state: String) {
        let name: String
        switch mode {
        case .teleoperated: name = "Teleoperated"
        case .autonomous: name = "Autonomous"
        case .test: name = "Test"
        }
        let state = estop ? "E-Stopped" : (enabled ? "Enabled" : "Disabled")
        return (name, state)
    }

    /// 计时器的三位数：练习赛进行中是当前阶段剩余秒数；否则已使能时是已使能秒数；都没有是 000。
    static func timerDigits(practiceRemaining: TimeInterval?, enabledElapsed: TimeInterval?) -> String {
        if let remaining = practiceRemaining {
            return String(format: "%03d", Int(remaining.rounded(.up)))
        }
        if let elapsed = enabledElapsed {
            return String(format: "%03d", Int(elapsed.rounded(.down)))
        }
        return "000"
    }

    /// 电压：xx.xxV；未连接显示破折号。
    static func voltage(_ volts: Float?, connected: Bool) -> String {
        guard connected, let volts, volts.isFinite else { return "— V" }
        return String(format: "%.2fV", Double(volts))
    }

    /// 下拉框里一个 OpMode 的文字：「<颜色名>: <名字>」，和官方一致。
    static func opModeLabel(_ op: MRCOpModeInfo) -> String {
        "\(colorName(argb: op.textColor)): \(op.name)"
    }

    /// 官方用的命名颜色表（名字 → ARGB）。OpMode 自带的文字色归到最近的一个。
    static let namedColors: [(name: String, argb: UInt32)] = [
        ("Red", 0xFFFF0000), ("Green", 0xFF00FF00), ("Blue", 0xFF0000FF), ("Cyan", 0xFF00FFFF),
        ("Lime", 0xFF32CD32), ("Yellow", 0xFFFFFF00), ("Purple", 0xFF800080), ("Orange", 0xFFFFA500),
        ("Dark Green", 0xFF008000),
        ("Magenta", 0xFFFF00FF), ("White", 0xFFFFFFFF), ("Black", 0xFF000000), ("Gray", 0xFF808080),
        ("Pink", 0xFFFFC0CB), ("Brown", 0xFFA52A2A), ("Olive", 0xFF808000), ("Navy", 0xFF000080),
        ("Teal", 0xFF008080), ("Maroon", 0xFF800000), ("Silver", 0xFFC0C0C0), ("Gold", 0xFFFFD700),
    ]

    static func colorName(argb: UInt32) -> String {
        nearestNamedColor(argb: argb).name
    }

    static func color(argb: UInt32) -> Color {
        Color(sRGBHex: nearestNamedColor(argb: argb).argb & 0xFFFFFF)
    }

    private static func nearestNamedColor(argb: UInt32) -> (name: String, argb: UInt32) {
        let r = Double((argb >> 16) & 0xFF), g = Double((argb >> 8) & 0xFF), b = Double(argb & 0xFF)
        return namedColors.min { lhs, rhs in
            func distance(_ entry: (name: String, argb: UInt32)) -> Double {
                let dr = Double((entry.argb >> 16) & 0xFF) - r
                let dg = Double((entry.argb >> 8) & 0xFF) - g
                let db = Double(entry.argb & 0xFF) - b
                return dr * dr + dg * dg + db * db
            }
            return distance(lhs) < distance(rhs)
        } ?? ("White", 0xFFFFFFFF)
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
