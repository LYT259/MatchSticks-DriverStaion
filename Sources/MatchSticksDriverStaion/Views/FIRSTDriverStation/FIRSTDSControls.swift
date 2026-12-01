import SwiftUI

// MARK: - FIRST Driver Station 界面的图标与共用控件
//
// 官方界面用一套线框图标。SF Symbols 里有形状接近的直接用（统一白色、中等线宽）；
// 差得远的三枚（机器人头、八角叉、省略号框）按截图自己画。

enum FIRSTDSIcon {
    case opModes, gamepad, settings, log       // 左侧图标栏
    case chart, list, display, alerts          // 右侧图标栏
    case radio, robot, joysticks, transfer     // 状态灯卡片
    case refresh, estop, stopwatch

    /// 用 SF Symbols 的图标名；nil = 自己画。
    var symbol: String? {
        switch self {
        case .opModes: return "checklist"
        case .gamepad: return "gamecontroller"
        case .settings: return "gear"
        case .log: return "list.clipboard"
        case .chart: return "chart.xyaxis.line"
        case .list: return "list.bullet"
        case .display: return "tv"
        case .alerts: return "exclamationmark.triangle"
        case .radio: return "antenna.radiowaves.left.and.right"
        case .joysticks: return nil
        case .transfer: return "arrow.up.arrow.down"
        case .refresh: return "arrow.triangle.2.circlepath"
        case .estop: return nil
        case .stopwatch: return "stopwatch"
        case .robot: return nil
        }
    }
}

/// 官方风格的图标：白色线框，`size` 为外框边长。
struct FIRSTDSIconView: View {
    let icon: FIRSTDSIcon
    var size: CGFloat = FIRSTDS.Layout.railIconSize
    var tint: Color = FIRSTDS.text

    var body: some View {
        Group {
            switch icon {
            case .robot:
                RobotHeadShape()
                    .stroke(tint, style: StrokeStyle(lineWidth: size / 15, lineCap: .round, lineJoin: .round))
            case .estop:
                OctagonCrossShape()
                    .stroke(tint, style: StrokeStyle(lineWidth: size / 13, lineCap: .round, lineJoin: .round))
            case .joysticks:
                EllipsisBoxShape()
                    .stroke(tint, style: StrokeStyle(lineWidth: size / 13, lineCap: .round, lineJoin: .round))
            default:
                Image(systemName: icon.symbol ?? "questionmark")
                    .font(.system(size: size * 0.92, weight: .medium))
                    .symbolRenderingMode(.monochrome)
            }
        }
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: 自绘图标

/// 机器人头：圆角方脸、两眼、头顶折角天线、两侧短耳（官方「Robot Code」状态灯的图标）。
struct RobotHeadShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path()
        let head = CGRect(x: rect.minX + w * 0.17, y: rect.minY + h * 0.30, width: w * 0.66, height: h * 0.60)
        p.addRoundedRect(in: head, cornerSize: CGSize(width: w * 0.10, height: w * 0.10))
        // 天线：从脸顶偏左向上，再折向右上。
        p.move(to: CGPoint(x: rect.minX + w * 0.42, y: head.minY))
        p.addLine(to: CGPoint(x: rect.minX + w * 0.42, y: rect.minY + h * 0.12))
        p.addLine(to: CGPoint(x: rect.minX + w * 0.66, y: rect.minY + h * 0.12))
        // 两眼
        for eyeX in [0.36, 0.64] {
            p.move(to: CGPoint(x: rect.minX + w * eyeX, y: rect.minY + h * 0.50))
            p.addLine(to: CGPoint(x: rect.minX + w * eyeX, y: rect.minY + h * 0.68))
        }
        // 两耳
        let earY = rect.minY + h * 0.52
        p.move(to: CGPoint(x: rect.minX + w * 0.04, y: earY))
        p.addLine(to: CGPoint(x: head.minX, y: earY))
        p.move(to: CGPoint(x: head.maxX, y: earY))
        p.addLine(to: CGPoint(x: rect.maxX - w * 0.04, y: earY))
        return p
    }
}

/// 八边形加叉（官方 E-Stop 按钮）。
struct OctagonCrossShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let c = w * 0.29
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + c, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - c, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + c))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - c))
        p.addLine(to: CGPoint(x: rect.maxX - c, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + c, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - c))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + c))
        p.closeSubpath()
        let k = w * 0.22
        p.move(to: CGPoint(x: rect.midX - k, y: rect.midY - k * h / w))
        p.addLine(to: CGPoint(x: rect.midX + k, y: rect.midY + k * h / w))
        p.move(to: CGPoint(x: rect.midX + k, y: rect.midY - k * h / w))
        p.addLine(to: CGPoint(x: rect.midX - k, y: rect.midY + k * h / w))
        return p
    }
}

/// 圆角框里三点（官方「Joysticks」状态灯的图标）。
struct EllipsisBoxShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path()
        p.addRoundedRect(in: CGRect(x: rect.minX, y: rect.minY + h * 0.26, width: w, height: h * 0.48),
                         cornerSize: CGSize(width: h * 0.14, height: h * 0.14))
        for dotX in [0.28, 0.5, 0.72] {
            let center = CGPoint(x: rect.minX + w * dotX, y: rect.minY + h * 0.5)
            let r = w * 0.035
            p.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        }
        return p
    }
}

// MARK: 共用控件

/// 不自动压暗的按钮样式：系统 `.plain` 在按钮不可用时会把整个标签（连同底色）变暗，
/// 官方界面里的方块和按钮底色是固定的，压不压暗由各控件自己决定。
struct FIRSTDSPlainButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// 小方块按钮（E-Stop、刷新）：#464646 圆角方块，中间一枚图标。
struct FIRSTDSSquareButton: View {
    let icon: FIRSTDSIcon
    var size: CGSize
    var tint: Color = FIRSTDS.text
    var fill: Color = FIRSTDS.control
    var disabled = false
    var help = ""
    let action: () -> Void

    var body: some View {
        Button {
            // 不用 .disabled：它会连同底色一起压暗，方块就不再是官方的 #464646。
            if !disabled { action() }
        } label: {
            // 不可用时只把图标压暗。
            FIRSTDSIconView(icon: icon, size: min(size.width, size.height) * 0.58, tint: tint)
                .opacity(disabled ? 0.45 : 1)
                .frame(width: size.width, height: size.height)
                .background(fill, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.controlRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: FIRSTDS.Layout.controlRadius, style: .continuous))
        }
        .buttonStyle(FIRSTDSPlainButtonStyle())
        .help(help)
        .accessibilityLabel(help.isEmpty ? "Button" : help)
        .accessibilityRespondsToUserInteraction(!disabled)
    }
}

/// 状态灯条：全圆角的横条，开为绿、关为红。
struct FIRSTDSBar: View {
    let on: Bool
    var body: some View {
        Capsule()
            .fill(on ? FIRSTDS.barOn : FIRSTDS.barOff)
            .frame(height: FIRSTDS.Layout.barHeight)
            .accessibilityLabel(on ? "On" : "Off")
    }
}

/// 下拉框：近黑底、1pt 浅灰描边、圆角 5；内容是等宽字体、按选项着色，右侧一枚灰色箭头。
/// 选项按 `id` 认（OpMode 用 hash），选择值就是这个 id。点一下展开、再点一下收起
/// （和应用里其它选择框同一套弹出与开关逻辑）。
struct FIRSTDSPicker<Option, ID: Hashable>: View {
    let title: String
    let id: KeyPath<Option, ID>
    @Binding var selection: ID?
    let options: [Option]
    let label: (Option) -> String
    let color: (Option) -> Color
    var size: CGSize
    var enabled = true

    @State private var isOpen = false
    @State private var dismissal = SelectTriggerDismissal()

    private var selected: Option? {
        options.first { $0[keyPath: id] == selection }
    }

    private var listHeight: CGFloat {
        CGFloat(min(192, max(44, options.count * 30 + 10)))
    }

    var body: some View {
        Button {
            if dismissal.intent(isPresented: isOpen) == .close { close() } else { open() }
        } label: {
            HStack(spacing: 4) {
                Text(selected.map(label) ?? "—")
                    .font(FIRSTDS.mono())
                    .foregroundStyle(selected.map(color) ?? FIRSTDS.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(sRGBHex: 0xAAAAAA))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .background(FIRSTDS.field, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous)
                    .strokeBorder(FIRSTDS.fieldBorder, lineWidth: FIRSTDS.Layout.fieldBorderWidth)
            )
            .contentShape(RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(selected.map(label) ?? "")
        .background(DSInstantPopover(isPresented: $isOpen, dismissal: dismissal,
                                     contentSize: CGSize(width: size.width, height: listHeight)) {
            optionList
        })
        .disabled(!enabled || options.isEmpty)
        .opacity(!enabled || options.isEmpty ? 0.55 : 1)
    }

    private var optionList: some View {
        VStack(spacing: 2) {
            ForEach(options, id: id) { option in
                let isSelected = option[keyPath: id] == selection
                Button {
                    selection = option[keyPath: id]
                    close()
                } label: {
                    HStack(spacing: 8) {
                        Text(label(option))
                            .font(FIRSTDS.mono())
                            .foregroundStyle(color(option))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(FIRSTDS.text)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28, alignment: .leading)
                    .background(isSelected ? Color.white.opacity(0.10) : .clear,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(5)
        .frame(width: size.width, height: listHeight, alignment: .top)
        .background(FIRSTDS.card)
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(FIRSTDS.fieldBorder, lineWidth: 1))
    }

    private func open() {
        guard !options.isEmpty else { return }
        isOpen = true
    }

    private func close() {
        isOpen = false
    }
}

/// 大按钮（Enable / Disabled / A-Stop）：圆角 12，白字。
struct FIRSTDSBigButton: View {
    let title: String
    let fill: Color
    var disabled = false
    var help = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 8)
                .padding(.bottom, 3)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(fill, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.bigButtonRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: FIRSTDS.Layout.bigButtonRadius, style: .continuous))
        }
        .buttonStyle(FIRSTDSPlainButtonStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
        .help(help)
        .accessibilityLabel(title)
    }
}

/// 卡片底：#2B2B2B 圆角 9。
struct FIRSTDSCard<Content: View>: View {
    var radius: CGFloat = FIRSTDS.Layout.cardRadius
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}
