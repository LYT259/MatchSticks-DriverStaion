import SwiftUI

// MARK: - FIRST Driver Station 界面的图标与共用控件
//
// 官方界面用一套实心线框图标。图标素材不能从官方程序里搬：SF Symbols 里有形状接近的直接用，
// 差得远的（机器人手臂、图表折线）按截图自己画。

enum FIRSTDSIcon {
    case opModes, gamepad, settings, reporting       // 左侧图标栏
    case graph, logs, displayAlerts, camera          // 右侧图标栏
    case radioPing, robotPing, connection, robotCode // 中间状态灯列
    case stopwatch, team, stop, popOut, refresh, clear
    case collapse, expand, leftArrow, rightArrow, moveUp, moveDown, rename

    /// 用 SF Symbols 的图标名；nil = 自己画。
    var symbol: String? {
        switch self {
        case .opModes: return nil
        case .gamepad: return "gamecontroller"
        case .settings: return "gearshape"
        case .reporting: return "ladybug"
        case .graph: return nil
        case .logs: return "list.bullet.rectangle"
        case .displayAlerts: return "waveform.path.ecg.rectangle"
        case .camera: return "video"
        case .radioPing: return "antenna.radiowaves.left.and.right"
        case .robotPing: return nil
        case .connection: return "arrow.up.arrow.down"
        case .robotCode: return "chevron.left.forwardslash.chevron.right"
        case .stopwatch: return "stopwatch"
        case .team: return "person.3.fill"
        case .stop: return "stop.circle"
        case .popOut: return "arrow.up.forward.app"
        case .refresh: return "arrow.clockwise"
        case .clear: return "trash"
        case .collapse: return "chevron.left"
        case .expand: return "chevron.right"
        case .leftArrow: return "arrow.left"
        case .rightArrow: return "arrow.right"
        case .moveUp: return "arrow.up"
        case .moveDown: return "arrow.down"
        case .rename: return "pencil.and.list.clipboard"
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
            case .opModes:
                RocketShape()
                    .stroke(tint, style: StrokeStyle(lineWidth: size / 12, lineCap: .round, lineJoin: .round))
            case .robotPing:
                RobotArmShape()
                    .stroke(tint, style: StrokeStyle(lineWidth: size / 13, lineCap: .round, lineJoin: .round))
            case .graph:
                ZigzagShape()
                    .stroke(tint, style: StrokeStyle(lineWidth: size / 12, lineCap: .round, lineJoin: .round))
            default:
                Image(systemName: icon.symbol ?? "questionmark")
                    .font(.system(size: size * 0.95, weight: .light))
                    .symbolRenderingMode(.monochrome)
            }
        }
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: 自绘图标

/// 机器人手臂：左下底座、两段臂、末端夹爪（官方「Robot Ping」状态灯的图标）。
struct RobotArmShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path()
        let base = CGRect(x: rect.minX + w * 0.10, y: rect.minY + h * 0.78, width: w * 0.30, height: h * 0.14)
        p.addRoundedRect(in: base, cornerSize: CGSize(width: w * 0.03, height: h * 0.03))
        let joint = CGPoint(x: rect.minX + w * 0.22, y: rect.minY + h * 0.76)
        let elbow = CGPoint(x: rect.minX + w * 0.40, y: rect.minY + h * 0.30)
        let wrist = CGPoint(x: rect.minX + w * 0.70, y: rect.minY + h * 0.22)
        p.move(to: joint)
        p.addLine(to: elbow)
        p.addLine(to: wrist)
        // 夹爪：两片短弧。
        p.move(to: CGPoint(x: rect.minX + w * 0.68, y: rect.minY + h * 0.20))
        p.addQuadCurve(to: CGPoint(x: rect.minX + w * 0.88, y: rect.minY + h * 0.30),
                       control: CGPoint(x: rect.minX + w * 0.80, y: rect.minY + h * 0.02))
        p.move(to: CGPoint(x: rect.minX + w * 0.70, y: rect.minY + h * 0.26))
        p.addQuadCurve(to: CGPoint(x: rect.minX + w * 0.92, y: rect.minY + h * 0.50),
                       control: CGPoint(x: rect.minX + w * 0.86, y: rect.minY + h * 0.24))
        p.addEllipse(in: CGRect(x: elbow.x - w * 0.05, y: elbow.y - h * 0.05, width: w * 0.10, height: h * 0.10))
        return p
    }
}

/// 斜着往上飞的火箭（官方 OpModes 页的图标）：箭形机身、两片尾翼、尾焰两道短线。SF 里没有火箭，自己画。
struct RocketShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let nose = CGPoint(x: rect.minX + w * 0.85, y: rect.minY + h * 0.15)
        let tail = CGPoint(x: rect.minX + w * 0.28, y: rect.minY + h * 0.72)
        let dx = (tail.x - nose.x), dy = (tail.y - nose.y)
        // 与机身垂直的方向上的半宽。
        let nx = 0.707 * w * 0.125, ny = 0.707 * h * 0.125
        let tailLeft = CGPoint(x: tail.x + nx, y: tail.y + ny)
        let tailRight = CGPoint(x: tail.x - nx, y: tail.y - ny)
        var p = Path()
        p.move(to: nose)
        p.addLine(to: tailLeft)
        p.addLine(to: tailRight)
        p.closeSubpath()
        // 尾翼：从机身两侧靠近尾部的地方向外伸。
        p.move(to: CGPoint(x: nose.x + dx * 0.62 + nx, y: nose.y + dy * 0.62 + ny))
        p.addLine(to: CGPoint(x: nose.x + dx * 0.62 + nx * 2.3, y: nose.y + dy * 0.62 + ny * 2.3))
        p.addLine(to: tailLeft)
        p.move(to: CGPoint(x: nose.x + dx * 0.62 - nx, y: nose.y + dy * 0.62 - ny))
        p.addLine(to: CGPoint(x: nose.x + dx * 0.62 - nx * 2.3, y: nose.y + dy * 0.62 - ny * 2.3))
        p.addLine(to: tailRight)
        // 尾焰。
        p.move(to: CGPoint(x: rect.minX + w * 0.24, y: rect.minY + h * 0.86))
        p.addLine(to: CGPoint(x: rect.minX + w * 0.14, y: rect.minY + h * 0.96))
        p.move(to: CGPoint(x: rect.minX + w * 0.06, y: rect.minY + h * 0.70))
        p.addLine(to: CGPoint(x: rect.minX + w * 0.01, y: rect.minY + h * 0.76))
        return p
    }
}

/// 一段折线（官方右侧图标栏的图表图标）。
struct ZigzagShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + w * 0.10, y: rect.minY + h * 0.74))
        p.addLine(to: CGPoint(x: rect.minX + w * 0.40, y: rect.minY + h * 0.40))
        p.addLine(to: CGPoint(x: rect.minX + w * 0.58, y: rect.minY + h * 0.56))
        p.addLine(to: CGPoint(x: rect.minX + w * 0.90, y: rect.minY + h * 0.22))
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

/// 状态灯：开是绿色实心圆，关是红色圆加一道白色斜线（官方的「禁止」标记）。
struct FIRSTDSIndicator: View {
    let on: Bool

    var body: some View {
        ZStack {
            Circle().fill(on ? FIRSTDS.barOn : FIRSTDS.barOff)
            if !on {
                DiagonalShape()
                    .stroke(FIRSTDS.text, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            }
        }
        .firstDSSize(FIRSTDS.Layout.indicatorSize)
        .accessibilityLabel(on ? "On" : "Off")
    }
}

/// 外框的对角线（从左上到右下）。
struct DiagonalShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path(from: CGPoint(x: rect.minX + rect.width * 0.27, y: rect.minY + rect.height * 0.27),
             to: CGPoint(x: rect.minX + rect.width * 0.73, y: rect.minY + rect.height * 0.73))
    }
}

/// 方形图标键：Refresh、View Camera 这类带底色的键，以及弹出、清空这类 32×32 的图标键。
struct FIRSTDSSquareButton: View {
    var symbol: String? = nil
    var icon: FIRSTDSIcon? = nil
    var size: CGSize
    var tint: Color = FIRSTDS.text
    /// nil = 没有底色（OpModes 页里的弹出键）。
    var fill: Color? = FIRSTDS.button
    var radius: CGFloat = FIRSTDS.Layout.controlRadius
    var disabled = false
    /// 刷新进行中：图标转圈。只有动作被接受才置真，反馈不脱离真实动作。
    var spin = false
    var help = ""
    let action: () -> Void

    var body: some View {
        Button {
            // 不用 .disabled：它会连同底色一起压暗，方块就不再是官方的底色。
            if !disabled { action() }
        } label: {
            Group {
                if let icon {
                    FIRSTDSIconView(icon: icon, size: min(size.width, size.height) * 0.5, tint: tint)
                        .rotationEffect(.degrees(spin ? 360 : 0))
                        .animation(spin ? .linear(duration: 0.8).repeatForever(autoreverses: false) : .default,
                                   value: spin)
                } else {
                    Image(systemName: symbol ?? "questionmark")
                        .font(.system(size: min(size.width, size.height) * 0.47, weight: .medium))
                        .foregroundStyle(tint)
                }
            }
            .opacity(disabled ? 0.42 : 1)
            .frame(width: size.width, height: size.height)
            .background {
                if let fill {
                    RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(FIRSTDSPlainButtonStyle())
        .help(help)
        .accessibilityLabel(help.isEmpty ? "Button" : help)
        .accessibilityRespondsToUserInteraction(!disabled)
    }
}

/// 下拉框：近黑底、1pt 浅灰描边、圆角 6；内容是等宽字体、按选项着色，右侧一枚灰色箭头。
/// 不可用时是中灰底、无描边。选项按 `id` 认，选择值就是这个 id；点一下展开、再点一下收起。
struct FIRSTDSPicker<Option, ID: Hashable>: View {
    let title: String
    let id: KeyPath<Option, ID>
    @Binding var selection: ID?
    let options: [Option]
    let label: (Option) -> String
    let color: (Option) -> Color
    var size: CGSize
    var enabled = true
    /// 没有选项时也保持可用外观（官方的 TeleOperated 下拉在机器人没报 OpMode 时仍是深色带描边）。
    var litWhenEmpty = false

    @State private var isOpen = false
    @State private var dismissal = SelectTriggerDismissal()

    private var selected: Option? {
        options.first { $0[keyPath: id] == selection }
    }

    private var usable: Bool { enabled && !options.isEmpty }
    private var lit: Bool { enabled && (!options.isEmpty || litWhenEmpty) }

    private var listHeight: CGFloat {
        CGFloat(min(176, max(44, options.count * 30 + 10)))
    }

    var body: some View {
        Button {
            // 不用 .disabled：它会连同底色一起压暗，不可用的下拉就不再是官方的中灰。
            guard usable else { return }
            if dismissal.intent(isPresented: isOpen) == .close { close() } else { open() }
        } label: {
            HStack(spacing: 4) {
                Text(selected.map(label) ?? "")
                    .font(FIRSTDS.mono())
                    .foregroundStyle(lit ? (selected.map(color) ?? FIRSTDS.text) : Color(sRGBHex: 0x3A3A3A))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(lit ? Color(sRGBHex: 0xB4B4B4) : Color(sRGBHex: 0x4E4E4E))
                    .accessibilityHidden(true)
            }
            .padding(.leading, 12)
            .padding(.trailing, 9)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .background(lit ? FIRSTDS.field : FIRSTDS.fieldDisabled,
                        in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous))
            .overlay {
                if lit {
                    RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous)
                        .strokeBorder(FIRSTDS.fieldBorder, lineWidth: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(selected.map(label) ?? "")
        .accessibilityRespondsToUserInteraction(usable)
        .background(DSInstantPopover(isPresented: $isOpen, dismissal: dismissal,
                                     contentSize: CGSize(width: size.width, height: listHeight)) {
            optionList
        })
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
        guard usable else { return }
        isOpen = true
    }

    private func close() {
        isOpen = false
    }
}

/// 文本框：近黑底、1pt 浅灰描边、圆角 6；不可用时中灰底、无描边。
struct FIRSTDSTextField: View {
    let title: String
    @Binding var text: String
    var size: CGSize
    var enabled = true
    var mono = true
    var onCommit: () -> Void = {}

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .font(mono ? FIRSTDS.mono() : FIRSTDS.label())
            .foregroundStyle(enabled ? FIRSTDS.text : Color(sRGBHex: 0x3A3A3A))
            .padding(.horizontal, 12)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .background(enabled ? FIRSTDS.field : FIRSTDS.fieldDisabled,
                        in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous))
            .overlay {
                if enabled {
                    RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous)
                        .strokeBorder(FIRSTDS.fieldBorder, lineWidth: 1)
                }
            }
            .disabled(!enabled)
            .onSubmit(onCommit)
            .accessibilityLabel(title)
    }
}

/// 开关：40×20 的胶囊。开：浅蓝轨道、白滑块在右；关：深灰轨道带灰边、白滑块在左。
struct FIRSTDSToggle: View {
    @Binding var isOn: Bool
    var enabled = true
    var action: (() -> Void)? = nil

    var body: some View {
        Button {
            if let action { action() } else { isOn.toggle() }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? FIRSTDS.toggleOn : Color(sRGBHex: 0x1A1A1A))
                if !isOn {
                    Capsule().strokeBorder(FIRSTDS.toggleOffBorder, lineWidth: 1)
                }
                Circle()
                    .fill(Color.white)
                    .frame(width: 16, height: 16)
                    .padding(.horizontal, 2)
            }
            .frame(width: 40, height: 20)
            .opacity(enabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(FIRSTDSPlainButtonStyle())
        .disabled(!enabled)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// 卡片底：#2B2B2B 圆角 6。
struct FIRSTDSCard<Content: View>: View {
    var radius: CGFloat = FIRSTDS.Layout.cardRadius
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// 置于给定内容区矩形的定位修饰：FIRST 风格的页面全按官方控件坐标摆放。
private struct FIRSTDSFrameModifier: ViewModifier {
    let rect: CGRect
    let alignment: Alignment

    func body(content: Content) -> some View {
        content
            .frame(width: rect.width, height: rect.height, alignment: alignment)
            .position(x: rect.midX, y: rect.midY)
    }
}

extension View {
    /// 把视图放进所在区块的坐标 `rect`（原点在区块左上角）。
    func firstDSFrame(_ rect: CGRect, alignment: Alignment = .topLeading) -> some View {
        modifier(FIRSTDSFrameModifier(rect: rect, alignment: alignment))
    }

    /// 把视图放进内容区坐标 `rect`，所在区块的原点取页面区 `page` 的左上角。
    func firstDSFrame(_ rect: CGRect, in page: CGRect, alignment: Alignment = .topLeading) -> some View {
        firstDSFrame(rect.offsetBy(dx: -page.minX, dy: -page.minY), alignment: alignment)
    }

    /// 固定成给定尺寸。
    func firstDSSize(_ size: CGSize) -> some View {
        frame(width: size.width, height: size.height)
    }
}
