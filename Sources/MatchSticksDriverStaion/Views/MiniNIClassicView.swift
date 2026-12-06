import SwiftUI
import DSCore

/// Mini Driver Station 的 FRC Driver Station（NI 经典款）界面：Operation 页。
///
/// 版式照官方 FRC Driver Station 26.0 的 Operation 页 @2x 截图逐项量出来：内容区 200pt 高，
/// 左起是图标栏、模式清单与 Enable / Disable、时间与 PC 状态卡、队伍 / 电压 / 状态灯、消息面板、
/// 右侧标签栏。官方窗口宽 1026；本应用的 Mini 占满屏宽，多出来的宽度全给消息面板。
/// 官方只有 Operation 页有截图，其余标签页（Diagnostics / Settings / USB / Power、Charts 等）
/// 只画出图标，不实现。
enum NICDS {
    static let background = Color(sRGBHex: 0x2A2A2A)
    /// 卡片、消息面板的外框和底面。
    static let frame = Color(sRGBHex: 0x464646)
    /// 清单里未选中的行、Enable 键、下拉框。
    static let raised = Color(sRGBHex: 0x4B4B4B)
    /// 选中的行、Disable 键、消息面板的底。
    static let sunken = Color(sRGBHex: 0x2D2D2D)
    /// 行与按钮四周 1pt 的暗边。
    static let border = Color(sRGBHex: 0x282828)
    static let rail = Color(sRGBHex: 0x393939)
    static let railBorder = Color(sRGBHex: 0x474747)
    /// 图标栏右侧那条 5pt 宽的竖条，选中项的青色指示条画在它上面。
    static let strip = Color(sRGBHex: 0x515151)
    static let tileSeparator = Color(sRGBHex: 0x161616)
    static let icon = Color(sRGBHex: 0x969696)
    static let cyan = Color(sRGBHex: 0x01D3FF)
    static let green = Color(sRGBHex: 0x2EDC00)
    static let yellow = Color(sRGBHex: 0xDCAE00)
    static let red = Color(sRGBHex: 0xFF1400)
    static let disableText = Color(sRGBHex: 0xFF0000)
    static let enableIdleText = Color(sRGBHex: 0x003300)
    static let enableLiveText = Color(sRGBHex: 0x00B000)
    static let enableOnText = Color(sRGBHex: 0x00FF00)
    static let close = Color(sRGBHex: 0x5D1111)
    static let warning = Color(sRGBHex: 0xFFDB44)
    static let errorText = Color(sRGBHex: 0xF01414)
    static let messageText = Color(sRGBHex: 0x24B1FF)
    static let elapsedText = Color(sRGBHex: 0xE2FFFF)
    static let elapsedBox = Color(sRGBHex: 0x454545)
    static let plugIcon = Color(sRGBHex: 0xCDCDCD)
    static let headerIcon = Color(sRGBHex: 0xACACAC)

    static func label(_ size: CGFloat = 13, weight: Font.Weight = .regular) -> Font {
        .custom("Roboto", size: size).weight(weight)
    }

    enum Layout {
        static let height: CGFloat = 200
        static let railWidth: CGFloat = 38
        static let cardTop: CGFloat = 6
        static let cardHeight: CGFloat = 185.5
        static let cardRadius: CGFloat = 3
        static let modeCard = CGRect(x: 48, y: 6, width: 181, height: 185.5)
        static let middleCard = CGRect(x: 230, y: 6, width: 214.5, height: 185.5)
        static let teamColumnX: CGFloat = 446
        static let teamColumnWidth: CGFloat = 168.5
        static let messagesX: CGFloat = 617
        /// 消息面板右边留给标签栏的宽度（面板右框到窗口右缘）。
        static let trailingWidth: CGFloat = 45.5
        static let tabsWidth: CGFloat = 37
    }
}

/// 等宽数字读数。官方用的是一款很窄的数码字体，不能随包分发；这里用 Roboto Mono 加粗，
/// 横向压到官方量到的宽度，字高不变。
struct NICDigitalText: View {
    let text: String
    let fontSize: CGFloat
    let width: CGFloat
    let color: Color

    private var scaleX: CGFloat {
        let natural = CGFloat(max(text.count, 1)) * 0.6 * fontSize
        return natural > 0 ? min(1, width / natural) : 1
    }

    var body: some View {
        Text(text)
            .font(.custom("Roboto Mono", size: fontSize).weight(.bold))
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .scaleEffect(x: scaleX, y: 1)
            .frame(width: width, alignment: .leading)
            .accessibilityLabel(text)
    }
}

struct MiniNIClassicView: View {
    let model: DSModel
    let flow: DriverStationWindowFlow
    var openPermissions: () -> Void = {}

    private var L: NICDS.Layout.Type { NICDS.Layout.self }
    private var practiceRunning: Bool { model.practiceActive }
    private var timerRunning: Bool { practiceRunning || model.enabled }

    var body: some View {
        // 计时器随显示帧推进；没有在跑的计时时停住不重绘。
        TimelineView(.animation(paused: !timerRunning)) { _ in
            GeometryReader { geo in
                let width = max(geo.size.width, L.messagesX + 60 + L.trailingWidth)
                let messagesWidth = width - L.messagesX - L.trailingWidth
                layout(messagesWidth: messagesWidth)
                    .frame(width: width, height: L.height, alignment: .topLeading)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                    .clipped()
            }
        }
        .background(NICDS.background)
        .environment(\.colorScheme, .dark)
    }

    // MARK: 整体布局

    private func layout(messagesWidth: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            rail.nicFrame(CGRect(x: 0, y: 0, width: L.railWidth, height: L.height))
            modeCard.nicFrame(L.modeCard)
            middleCard.nicFrame(L.middleCard)
            teamColumn.nicFrame(CGRect(x: L.teamColumnX, y: 0, width: L.teamColumnWidth, height: L.height))
            messagesPanel
                .frame(width: messagesWidth)
                .nicFrame(CGRect(x: L.messagesX, y: L.cardTop, width: messagesWidth, height: 187))
            rightTabs.nicFrame(CGRect(x: L.messagesX + messagesWidth + L.trailingWidth - L.tabsWidth,
                                      y: 0, width: L.tabsWidth, height: L.height))
        }
        .frame(width: L.messagesX + messagesWidth + L.trailingWidth, height: L.height, alignment: .topLeading)
    }

    // MARK: 左侧图标栏

    /// 五个标签，各 36–37pt 高：Operation（已复刻）、Diagnostics、Settings、USB、Power。
    /// 后面四个没有官方截图，只画出图标。
    private static let railItems: [(symbol: String, height: CGFloat)] = [
        ("steeringwheel", 36), ("battery.100", 37), ("gearshape", 37), ("", 36), ("bolt.fill", 36),
    ]

    private var rail: some View {
        ZStack(alignment: .topLeading) {
            // 外框 x 0…33、y 4…194：靠左的两个角是圆的，1pt 深色描边，内圈上缘 y 5…6、下缘 192…193 各一道亮线，
            // 亮线靠右到竖条处渐暗。
            ZStack(alignment: .topLeading) {
                Rectangle().fill(NICDS.rail)
                edgeLine(y: 1, colors: (0x363636, 0x272727, 0x1E1E1E))
                edgeLine(y: 188, colors: (0x373737, 0x282828, 0x1E1E1E))
                // 行间 1pt 暗边（外框顶在 y 4，标签从 y 6 起）。
                ForEach(Array(Self.railItems.enumerated()), id: \.offset) { index, item in
                    if index < Self.railItems.count - 1 {
                        // 标签高 36 / 37 / …，每条暗边自己再占 1pt：暗边在 y 42 / 80 / 118 / 155。
                        let top = 2 + CGFloat(index) + Self.railItems[...index].reduce(0) { $0 + $1.height }
                        Rectangle().fill(NICDS.tileSeparator).frame(width: 33, height: 1).offset(y: top)
                    }
                }
            }
            .frame(width: 33, height: 190, alignment: .topLeading)
            .clipShape(NICRailShape())
            .overlay(NICRailShape(inset: 0.5).stroke(Color(sRGBHex: 0x191919), lineWidth: 1))
            .offset(y: 4)
            // 竖条 x 33…38：贴图标的一头全高（y 5.5…193.5），另一头上下各收 5.75pt；
            // 描边只画上、右、下三边并留在轮廓以内（左边由分隔线盖住）。
            ZStack(alignment: .topLeading) {
                NICFlagStrip(taper: 5.75).fill(NICDS.strip)
                    .frame(width: 5, height: 188)
                NICFlagStrip(taper: 5.75)
                    .stroke(Color(sRGBHex: 0x1E1E1E), lineWidth: 1)
                    .frame(width: 4.5, height: 188)
                // Operation 的青色指示条画在竖条正中：x 34…37.5、y 11…39。
                Rectangle().fill(NICDS.cyan).frame(width: 3.5, height: 28)
                    .offset(x: 1, y: 5.5)
            }
            .offset(x: 33, y: 5.5)
            // 图标中心 x 17.5，落在各行底色的正中。
            VStack(spacing: 0) {
                ForEach(Array(Self.railItems.enumerated()), id: \.offset) { index, item in
                    railIcon(index)
                        .frame(width: 33, height: item.height)
                        .offset(x: 1)
                        .help(index == 0 ? "Operation" : tr("本应用暂不支持这项设置"))
                        .accessibilityLabel(index == 0 ? "Operation" : "Not available")
                    if index < Self.railItems.count - 1 {
                        Color.clear.frame(width: 0, height: 1)
                    }
                }
            }
            .offset(y: L.cardTop)
            // 图标与竖条之间 1pt 的分隔线。
            Rectangle().fill(NICDS.railBorder).frame(width: 1, height: 186).offset(x: 32, y: L.cardTop)
        }
        .frame(width: L.railWidth, height: L.height, alignment: .topLeading)
    }

    /// 外框内圈顶上 / 底下的 1pt 亮线：x 0…33，最后 15% 渐到竖条处的颜色。
    private func edgeLine(y: CGFloat, colors: (UInt32, UInt32, UInt32)) -> some View {
        LinearGradient(stops: [
            .init(color: Color(sRGBHex: colors.0), location: 0),
            .init(color: Color(sRGBHex: colors.0), location: 0.85),
            .init(color: Color(sRGBHex: colors.1), location: 0.94),
            .init(color: Color(sRGBHex: colors.2), location: 1),
        ], startPoint: .leading, endPoint: .trailing)
            .frame(width: 33, height: 1)
            .offset(y: y)
    }

    /// USB 那一枚官方是细长的三叉形，SF 里没有对应的，自己画。
    @ViewBuilder private func railIcon(_ index: Int) -> some View {
        if Self.railItems[index].symbol.isEmpty {
            NIUSBShape()
                .stroke(NICDS.icon, style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
                .frame(width: 8, height: 23)
        } else if index == 1 {
            // 官方的电池图标是竖着的电池包，14×22：先把符号压到这个尺寸再转 90°。
            Image(systemName: Self.railItems[index].symbol)
                .font(.system(size: 20, weight: .regular))
                .scaleEffect(x: 22.0 / 29, y: 14.0 / 13.5)
                .rotationEffect(.degrees(90))
                .foregroundStyle(NICDS.icon)
        } else {
            // 官方的外框：方向盘和齿轮 19×19，闪电 11×19。
            Image(systemName: Self.railItems[index].symbol)
                .font(.system(size: index == 4 ? 17 : 18.5, weight: .medium))
                .foregroundStyle(index == 0 ? NICDS.cyan : NICDS.icon)
        }
    }

    // MARK: 模式清单与 Enable / Disable

    /// NI 的四个模式行：TeleOperated / Autonomous / Test 对应驾驶台的三个模式；官方的 Practice 是
    /// 切到练习赛标签页，本应用没有那一页的基准，所以这一行直接按当前的练习赛时间起一场练习赛。
    private var modeRows: [(title: String, active: Bool, action: () -> Void)] {
        [
            (title: "TeleOperated", active: model.mode == .teleoperated && !practiceRunning,
             action: { switchMode(to: .teleoperated) }),
            (title: "Autonomous", active: model.mode == .autonomous && !practiceRunning,
             action: { switchMode(to: .autonomous) }),
            (title: "Practice", active: practiceRunning, action: {
                // 使能或练习赛进行中不点；急停、全局停机键这些由模型自己拦，并把拒绝原因记进日志。
                guard !(practiceRunning || model.enabled) else { return }
                model.startPractice()
            }),
            (title: "Test", active: model.mode == .test && !practiceRunning,
             action: { switchMode(to: .test) }),
        ]
    }

    /// 使能或练习赛进行中不换模式。
    private func switchMode(to mode: NIMode) {
        guard !(model.enabled || practiceRunning) else { return }
        model.setMode(mode)
    }

    /// 现在能不能起练习赛（只用来告诉辅助功能这一行点不点得动）：急停未锁存、没有在跑的练习赛或使能、全局停机键可用。
    private var canStartPractice: Bool {
        !model.estopEngaged && !practiceRunning && !model.enabled && model.stopGateAllowsEnable
    }

    private var modeCard: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: L.cardRadius, style: .continuous).fill(NICDS.frame)
            // 清单：x 9…162，每行 21.5 高加 1pt 暗边，四周也是暗边。
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(modeRows.enumerated()), id: \.offset) { _, row in
                    Button(action: row.action) {
                        Text(row.title)
                            .font(NICDS.label())
                            .foregroundStyle(.white)
                            .padding(.leading, 11)
                            .frame(width: 153, height: 21.5, alignment: .leading)
                            .background(row.active ? NICDS.sunken : NICDS.raised)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // 不用 .disabled：plain 样式会连底色一起压暗，行就不再是官方的两种灰。
                    .accessibilityRespondsToUserInteraction(
                        row.title == "Practice" ? canStartPractice : !(model.enabled || practiceRunning))
                    .help(row.title == "Practice"
                          ? (canStartPractice ? tr("开始练习赛") : model.globalStopExplanation)
                          : row.title)
                    .accessibilityAddTraits(row.active ? .isSelected : [])
                    .overlay(alignment: .bottom) { Rectangle().fill(NICDS.border).frame(height: 1) }
                }
            }
            .overlay(Rectangle().strokeBorder(NICDS.border, lineWidth: 1))
            .nicFrame(CGRect(x: 9, y: 11, width: 153, height: 90))

            // Enable / Disable：各 76 宽、58 高，中间 1pt 暗边。
            HStack(spacing: 1) {
                Button {
                    // 不用 .disabled（会把底色压暗）：能不能使能由动作自己拦，外观交给字色。
                    guard model.canEnable, !model.remoteEstopReported else { return }
                    model.setEnabled(true)
                } label: {
                    Text("Enable")
                        .font(NICDS.label(17, weight: .bold))
                        .foregroundStyle(enableTextColor)
                        .frame(width: 75.5, height: 58)
                        .background(NICDS.raised)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityRespondsToUserInteraction(model.canEnable && !model.remoteEstopReported)
                .help(model.enableActionExplanation)
                .accessibilityLabel("Enable")
                Button { model.setEnabled(false) } label: {
                    Text("Disable")
                        .font(NICDS.label(17, weight: .bold))
                        .foregroundStyle(NICDS.disableText)
                        .frame(width: 75.5, height: 58)
                        .background(NICDS.sunken)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tr("失能机器人"))
                .accessibilityLabel("Disable")
            }
            .background(NICDS.border)
            .overlay(Rectangle().strokeBorder(NICDS.border, lineWidth: 1))
            .nicFrame(CGRect(x: 9, y: 119, width: 153, height: 58))
        }
    }

    /// Enable 的字色：不可使能时是官方那种暗绿（看上去像禁用），可使能时提亮，已使能最亮。
    private var enableTextColor: Color {
        if model.enabled { return NICDS.enableOnText }
        return model.canEnable ? NICDS.enableLiveText : NICDS.enableIdleText
    }

    // MARK: 中间：时间、PC 状态、窗口、站位

    /// 已使能时间 / 练习赛剩余时间：分:秒.十分。
    private var elapsedText: String {
        let seconds = practiceRunning ? model.livePracticeDisplay.remaining
            : (model.enabled ? model.enabledElapsed : 0)
        let total = max(0, seconds.isFinite ? seconds : 0)
        return String(format: "%d:%04.1f", Int(total) / 60, total.truncatingRemainder(dividingBy: 60))
    }

    private var middleCard: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: L.cardRadius, style: .continuous).fill(NICDS.frame)
            // Elapsed Time
            Rectangle().fill(NICDS.elapsedBox).nicFrame(CGRect(x: 106, y: 6, width: 94.5, height: 28))
            TimelineView(.animation(paused: !timerRunning)) { _ in
                NICDigitalText(text: elapsedText, fontSize: 19, width: 60, color: NICDS.elapsedText)
            }
            .nicFrame(CGRect(x: 116, y: 9.5, width: 60, height: 21))
            label("Elapsed Time", centerY: 23.5)

            // PC Battery / PC CPU %
            Image(systemName: "powerplug.fill")
                .font(.system(size: 13, weight: .medium))
                .rotationEffect(.degrees(90))
                .foregroundStyle(NICDS.plugIcon)
                .nicFrame(CGRect(x: 7, y: 57, width: 18.5, height: 11))
            label("PC Battery", centerY: 62.5)
            bar(fill: model.macStatus.batteryPercent.map { Double($0) / 100 }, color: NICDS.green, y: 57)
            label("PC CPU %", centerY: 85.5)
            bar(fill: model.macStatus.systemCPUPercent / 100, color: NICDS.yellow, y: 80)

            // Window
            label("Window", centerY: 130)
            windowButtons.nicFrame(CGRect(x: 108, y: 118, width: 88.5, height: 24.5))

            // Team Station
            label("Team Station", centerY: 166.25)
            stationCombo.nicFrame(CGRect(x: 108, y: 154, width: 89, height: 24.5))
        }
    }

    /// 右对齐的行标签，右缘离卡片左缘 98pt。
    private func label(_ title: String, centerY: CGFloat) -> some View {
        Text(title)
            .font(NICDS.label())
            .foregroundStyle(.white)
            .lineLimit(1)
            .nicFrame(CGRect(x: 0, y: centerY - 9, width: 98, height: 18), alignment: .trailing)
    }

    /// 横向电量表：1pt 暗边，里面 9pt 高的槽和填充。
    private func bar(fill: Double?, color: Color, y: CGFloat) -> some View {
        let fraction = fill.map { max(0, min(1, $0)) }
        return ZStack(alignment: .leading) {
            Rectangle().fill(NICDS.border)
            ZStack(alignment: .leading) {
                Rectangle().fill(NICDS.sunken)
                if let fraction {
                    Rectangle().fill(color).frame(width: 87.5 * fraction)
                }
            }
            .padding(1)
        }
        .nicFrame(CGRect(x: 108, y: y, width: 89, height: 11))
        .accessibilityLabel(fraction.map { "\(Int($0 * 100))%" } ?? "N/A")
    }

    /// Window 的两个小键只换 Operation 面板的停靠位置，本应用的 Mini 固定贴底，所以只画出样子。
    private var windowButtons: some View {
        HStack(spacing: 1) {
            windowButton(icon: "arrow.turn.up.left", tint: NICDS.sunken).frame(width: 44.5)
            windowButton(icon: "rectangle", tint: NICDS.raised).frame(width: 43)
        }
        .background(NICDS.border)
        .overlay(Rectangle().strokeBorder(NICDS.border, lineWidth: 1))
    }

    private func windowButton(icon: String, tint: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(NICDS.icon)
            .frame(maxHeight: .infinity)
            .background(tint)
            .help(tr("本应用暂不支持这项设置"))
    }

    private static let stations: [AllianceStation] = [.red1, .red2, .red3, .blue1, .blue2, .blue3]

    private var stationUsable: Bool { !(model.enabled || practiceRunning) }

    private var stationCombo: some View {
        Button {
            if stationDismissal.intent(isPresented: stationOpen) == .close { stationOpen = false } else if stationUsable {
                stationOpen = true
            }
        } label: {
            HStack(spacing: 0) {
                Text(FIRSTDSReadout.stationLabel(model.alliance))
                    .font(NICDS.label())
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
                NIDownArrow()
                    .fill(NICDS.icon)
                    .frame(width: 21, height: 12)
                    .padding(.trailing, 8.5)
                    .accessibilityHidden(true)
            }
            .padding(.leading, 8)
            .frame(width: 89, height: 24.5, alignment: .leading)
            .background(NICDS.raised)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRespondsToUserInteraction(stationUsable)
        .overlay(Rectangle().strokeBorder(NICDS.border, lineWidth: 1))
        .accessibilityLabel("Team Station")
        .accessibilityValue(FIRSTDSReadout.stationLabel(model.alliance))
        .background(DSInstantPopover(isPresented: $stationOpen, dismissal: stationDismissal,
                                     contentSize: CGSize(width: 89, height: CGFloat(Self.stations.count) * 26 + 10)) {
            NICStationList(stations: Self.stations, selected: model.alliance, choose: chooseStation)
        })
    }

    private func chooseStation(_ station: AllianceStation) {
        model.setAlliance(station)
        stationOpen = false
    }

    @State private var stationOpen = false
    @State private var stationDismissal = SelectTriggerDismissal()

    // MARK: 队伍 / 电压 / 状态灯 / 状态文字

    /// 官方的状态文字。
    static func statusText(connected: Bool, hasCode: Bool, enabled: Bool, robotEnabled: Bool,
                           estop: Bool, brownout: Bool, watchdogHealthy: Bool) -> String {
        if estop { return "Emergency Stopped" }
        if !connected { return "No Robot Communication" }
        if !hasCode { return "No Robot Code" }
        if !watchdogHealthy { return "Watchdog Not Fed" }
        if brownout { return "Brownout" }
        return enabled && robotEnabled ? "Robot Enabled" : "Robot Disabled"
    }

    /// 没连接时官方消息面板里常驻的那一条（44004），逐字照官方。
    static let noRobotMessage = "The Driver Station has lost communication with the robot."

    private var statusLines: [String] {
        let text = Self.statusText(connected: model.commConnected, hasCode: model.robotTrace.hasRobotCode,
                                   enabled: model.enabled, robotEnabled: model.robotStatus.enabled,
                                   estop: model.estopEngaged || model.remoteEstopReported,
                                   brownout: model.robotStatus.brownout, watchdogHealthy: model.watchdogHealthy)
        return text == "No Robot Communication" ? ["No Robot", "Communication"] : [text]
    }

    private var teamColumn: some View {
        ZStack(alignment: .topLeading) {
            Text("Team #")
                .font(NICDS.label(18))
                .foregroundStyle(.white)
                .nicFrame(CGRect(x: 26, y: 5, width: 61, height: 19), alignment: .leading)
            NICDigitalText(text: model.teamNumber > 0 ? String(model.teamNumber) : "-----",
                           fontSize: 19, width: 49, color: .white)
                .nicFrame(CGRect(x: 103, y: 5, width: 49, height: 19))
            NIBatteryIcon()
                .nicFrame(CGRect(x: 26, y: 34, width: 53, height: 32))
            NICDigitalText(text: voltageText, fontSize: 19, width: 29, color: NICDS.icon)
                .nicFrame(CGRect(x: 123, y: 54, width: 29, height: 10))

            ForEach(Array(indicatorRows.enumerated()), id: \.offset) { _, row in
                Text(row.name)
                    .font(NICDS.label())
                    .foregroundStyle(.white)
                    .nicFrame(CGRect(x: 0, y: row.baseline - 9.2, width: 129.5, height: 18), alignment: .trailing)
                Rectangle()
                    .fill(row.on ? NICDS.green : NICDS.red)
                    .nicFrame(CGRect(x: 135, y: row.barTop, width: 18, height: 8))
                    .accessibilityLabel("\(row.name): \(row.on ? "On" : "Off")")
            }

            // 「No Robot / Communication」两行：以 x 89 为中心，基线 159 和 183。
            VStack(spacing: 6.5) {
                ForEach(Array(statusLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(NICDS.label(17.5, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
            }
            .nicFrame(CGRect(x: 0, y: 145.5, width: 178, height: 40))
        }
        .frame(width: L.teamColumnWidth, height: L.height, alignment: .topLeading)
    }

    /// 电压两位小数（和官方的「-----」一样是五个字符）；没连接时显示「-----」。
    private var voltageText: String {
        guard model.commConnected, model.batteryVolts.isFinite, model.batteryVolts > 0 else { return "-----" }
        return String(format: "%.2f", model.batteryVolts)
    }

    /// 三行状态灯：基线依次 86 / 103.5 / 121，红灯 8pt 高，上缘在基线上方 8pt。
    private var indicatorRows: [(name: String, on: Bool, baseline: CGFloat, barTop: CGFloat)] {
        [
            ("Communications", model.commConnected, 86, 78),
            ("Robot Code", model.commConnected && model.robotTrace.hasRobotCode, 103.5, 96),
            ("Joysticks", !model.joystickSlots.isEmpty, 121, 113),
        ]
    }

    // MARK: 消息面板

    /// 面板里的一条消息：机器人上报的错误按官方格式「级别 代码 位置: 内容」排，最近的在前；
    /// 没连接时有官方那条 44004；最后是驾驶台自己的日志。
    private struct Message {
        var severity: String? = nil
        var severityColor: Color = NICDS.warning
        var code: Int32? = nil
        var location: String? = nil
        var text: String
        var textColor: Color
    }

    private var messages: [Message] {
        var lines: [Message] = []
        for message in model.errorMessages.reversed().prefix(4) {
            let isError = message.flags & 0x01 != 0
            lines.append(Message(severity: isError ? "Error" : "Warning",
                                 severityColor: isError ? NICDS.errorText : NICDS.warning,
                                 code: message.errorCode,
                                 location: message.location.isEmpty ? "Robot" : message.location,
                                 text: message.details, textColor: NICDS.messageText))
        }
        if !model.commConnected {
            lines.append(Message(severity: "Warning", code: 44004, location: "FRC",
                                 text: Self.noRobotMessage, textColor: NICDS.messageText))
        }
        for line in model.dsEvents.reversed().prefix(6) where lines.count < 8 {
            lines.append(Message(text: line.text, textColor: NICDS.messageText))
        }
        return lines
    }

    private var messagesPanel: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: L.cardRadius, style: .continuous).fill(NICDS.frame)
            Image(systemName: "gearshape")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NICDS.headerIcon)
                .nicFrame(CGRect(x: 17, y: 6, width: 15, height: 15))
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 5) {
                    if !model.enabled && !model.enableExplanation.isEmpty {
                        MiniEnableGateNotice(model: model, openPermissions: openPermissions)
                    }
                    ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                        messageLine(message)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 3.5)
                .padding(.top, 6)
            }
            // 内容比面板窄时 ScrollView 会缩到内容的宽度，这里让它始终撑满。
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(NICDS.sunken)
            .padding(.leading, 8)
            .padding(.trailing, 6.5)
            .padding(.top, 27)
            .padding(.bottom, 6)
        }
    }

    private func messageLine(_ message: Message) -> some View {
        var line = Text(verbatim: "")
        if let severity = message.severity {
            line = line + Text(severity).foregroundStyle(message.severityColor) + Text(verbatim: " ")
        }
        if let code = message.code {
            line = line + Text(String(code)).foregroundStyle(.white) + Text(verbatim: " ")
        }
        if let location = message.location {
            line = line + Text("\(location): ").foregroundStyle(.white)
        }
        line = line + Text(message.text).foregroundStyle(message.textColor)
        return line
            .font(NICDS.label())
            .lineLimit(3)
    }

    // MARK: 右侧：关闭键与标签栏

    /// 关闭键对应官方关掉 Operation 面板回到主界面：这里是收起 Mini、回到完整驾驶台。
    /// 标签栏三项：Messages（已复刻）、Charts、Power；后两项没有官方截图，只画出图标。
    private var rightTabs: some View {
        ZStack(alignment: .topLeading) {
            // 关闭键左缘的 1pt 深色描边（y 0…32，左上角是圆的）。
            Rectangle().fill(Color(sRGBHex: 0x1D1D1D)).frame(width: 1, height: 32)
                .frame(width: 37, height: 32, alignment: .topLeading)
                .clipShape(NICRailShape())
            // 标签栏外框 x 989…1026、y 37…194：靠左的两个角是圆的，1pt 深色描边，内圈上缘 y 38…39、
            // 下缘 192…193 各一道亮线（只在标签区 995…1026）。三个标签各 50pt 高，行间 1pt 暗边；
            // 第二个标签顶上官方还有一道 1pt 亮线。
            ZStack(alignment: .topLeading) {
                Rectangle().fill(NICDS.rail)
                Rectangle().fill(Color(sRGBHex: 0x363636)).frame(width: 31, height: 1).offset(x: 6, y: 1)
                Rectangle().fill(Color(sRGBHex: 0x373737)).frame(width: 31, height: 1).offset(x: 6, y: 155)
                Rectangle().fill(Color(sRGBHex: 0x171717)).frame(width: 31, height: 1).offset(x: 6, y: 52)
                Rectangle().fill(Color(sRGBHex: 0x373737)).frame(width: 31, height: 1).offset(x: 6, y: 53)
                Rectangle().fill(Color(sRGBHex: 0x171717)).frame(width: 31, height: 1).offset(x: 6, y: 104)
            }
            .frame(width: 37, height: 157, alignment: .topLeading)
            .clipShape(NICRailShape())
            .overlay(NICRailShape(inset: 0.5).stroke(Color(sRGBHex: 0x191919), lineWidth: 1))
            .offset(y: 37)
            // 竖条 x 990…995（画在外框底色之上）：贴标签的一头全高（y 37…194），另一头上下各收 3.5pt。
            ZStack(alignment: .topLeading) {
                NICFlagStrip(taperTrailing: false, taper: 3.5).fill(NICDS.strip)
                    .frame(width: 5, height: 157)
                NICFlagStrip(taperTrailing: false, taper: 3.5)
                    .stroke(Color(sRGBHex: 0x1E1E1E), lineWidth: 1)
                    .frame(width: 4.5, height: 157)
                    .offset(x: 0.5)
                // Messages 的青色指示条：x 990…994、y 44…86。
                Rectangle().fill(NICDS.cyan).frame(width: 3.5, height: 42)
                    .offset(x: 0.25, y: 7)
            }
            .offset(x: 1, y: 37)
            // 图标中心 x 1009.5、y 63 / 115 / 167。
            tabIcon(0, y: 38)
            tabIcon(1, y: 90)
            tabIcon(2, y: 142)

            Button { flow.send(.returnToMainTapped) } label: {
                // 关闭键 x 990…1026：左侧 4.5pt 偏灰的红，左下角顺着竖条斜切，底下一道暗红、一道深色边线。
                ZStack(alignment: .topLeading) {
                    NICCloseShape().fill(NICDS.close)
                    Rectangle().fill(Color(sRGBHex: 0x581111)).frame(width: 36, height: 1).offset(y: 30)
                    Rectangle().fill(Color(sRGBHex: 0x191717)).frame(width: 36, height: 1).offset(y: 31)
                    Rectangle().fill(Color(sRGBHex: 0x643D3D)).frame(width: 4.5, height: 32)
                }
                .clipShape(NICCloseShape())
                .frame(width: 36, height: 32)
                .overlay(alignment: .topLeading) {
                    // 叉 14×15，中心 (1008, 14.5)。
                    NICCrossShape()
                        .stroke(NICDS.icon, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .frame(width: 12, height: 13)
                        .offset(x: 12, y: 8)
                }
                .contentShape(NICCloseShape())
            }
            .buttonStyle(.plain)
            .nicFrame(CGRect(x: 1, y: 0, width: 36, height: 32), alignment: .topLeading)
            .help(tr("隐藏迷你驾驶台并恢复完整主窗口。"))
            .accessibilityLabel(tr("返回完整驾驶台"))
        }
    }

    /// 标签图标：30×50 的格子里居中，中心 x 1009.5。
    private func tabIcon(_ index: Int, y: CGFloat) -> some View {
        // 官方的外框：信封 21×12、心电 19×22、分栏 21×12。SF 的宽高有出入，按外框校正。
        let widthScale: [CGFloat] = [21.0 / 17, 19.0 / 21.5, 21.0 / 16.5]
        let heightScale: [CGFloat] = [1, 1, 12.0 / 13]
        return Image(systemName: Self.tabSymbols[index])
            .font(.system(size: index == 1 ? 21 : 14, weight: .medium))
            .scaleEffect(x: widthScale[index], y: heightScale[index])
            .foregroundStyle(index == 0 ? NICDS.cyan : NICDS.icon)
            .frame(width: 30, height: 50)
            .offset(x: 5.5, y: y)
            .help(index == 0 ? "Messages" : tr("本应用暂不支持这项设置"))
            .accessibilityLabel(index == 0 ? "Messages" : "Not available")
    }

    private static let tabSymbols = ["envelope.fill", "waveform.path.ecg", "rectangle.split.2x1"]
}

/// Team Station 下拉的选项列表。
private struct NICStationList: View {
    let stations: [AllianceStation]
    let selected: AllianceStation
    let choose: (AllianceStation) -> Void

    var body: some View {
        VStack(spacing: 2) {
            ForEach(stations, id: \.self) { station in
                option(station)
            }
        }
        .padding(5)
        .frame(width: 89, height: CGFloat(stations.count) * 26 + 10, alignment: .top)
        .background(NICDS.raised)
    }

    private func option(_ station: AllianceStation) -> some View {
        let isSelected = station == selected
        return Button { choose(station) } label: {
            Text(FIRSTDSReadout.stationLabel(station))
                .font(NICDS.label())
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .background(isSelected ? Color.white.opacity(0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 官方的电池图形：灰色粗描边的电池身，顶上两个接线柱。
struct NIBatteryIcon: View {
    var body: some View {
        ZStack(alignment: .top) {
            HStack(spacing: 24) {
                RoundedRectangle(cornerRadius: 1).fill(NICDS.icon).frame(width: 9, height: 6.5)
                RoundedRectangle(cornerRadius: 1).fill(NICDS.icon).frame(width: 9, height: 6.5)
            }
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(NICDS.sunken)
                .overlay(RoundedRectangle(cornerRadius: 1, style: .continuous).strokeBorder(NICDS.icon, lineWidth: 3))
                .frame(width: 49, height: 25.5)
                .offset(y: 6)
        }
        .frame(width: 53, height: 32, alignment: .top)
        .accessibilityLabel("Robot Battery")
    }
}

/// 下拉框右侧的宽三角箭头。
struct NIDownArrow: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + 1))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + 1))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// 关闭键上的细叉。
struct NICCrossShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        return path
    }
}

/// USB 三叉：中间一根竖线顶着一个圆点，左边斜出一支带小方块，右边斜出一支带小圆点。
struct NIUSBShape: Shape {
    func path(in rect: CGRect) -> Path {
        let h = rect.height
        let mid = rect.midX
        var path = Path()
        path.move(to: CGPoint(x: mid, y: rect.maxY))
        path.addLine(to: CGPoint(x: mid, y: rect.minY + 2.6))
        path.addEllipse(in: CGRect(x: mid - 1.3, y: rect.minY, width: 2.6, height: 2.6))
        path.move(to: CGPoint(x: mid, y: rect.minY + h * 0.5))
        path.addLine(to: CGPoint(x: rect.minX + 1.2, y: rect.minY + h * 0.37))
        path.addRect(CGRect(x: rect.minX, y: rect.minY + h * 0.29, width: 2.4, height: 2.4))
        path.move(to: CGPoint(x: mid, y: rect.minY + h * 0.3))
        path.addLine(to: CGPoint(x: rect.maxX - 1.2, y: rect.minY + h * 0.17))
        path.addEllipse(in: CGRect(x: rect.maxX - 2.4, y: rect.minY + h * 0.08, width: 2.4, height: 2.4))
        return path
    }
}

/// 图标栏右侧那条 5pt 宽的竖条：贴着图标 / 标签的一头是全高，另一头上下各收进去 `taper`。
/// 填充时自动闭合；描边只画上、收口、下三边。
struct NICFlagStrip: Shape {
    /// 收口在右端（左侧图标栏）；false 时收口在左端（右侧标签栏）。
    var taperTrailing = true
    var taper: CGFloat = 5

    func path(in rect: CGRect) -> Path {
        let fullX = taperTrailing ? rect.minX : rect.maxX
        let tipX = taperTrailing ? rect.maxX : rect.minX
        var path = Path()
        path.move(to: CGPoint(x: fullX, y: rect.minY))
        path.addLine(to: CGPoint(x: tipX, y: rect.minY + taper))
        path.addLine(to: CGPoint(x: tipX, y: rect.maxY - taper))
        path.addLine(to: CGPoint(x: fullX, y: rect.maxY))
        // 不闭合：贴图标 / 标签的那一边不描边。
        return path
    }
}

/// 图标栏和标签栏的外框：左上、左下两个角是圆的（半径 3），右侧直角。
struct NICRailShape: InsettableShape {
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        UnevenRoundedRectangle(topLeadingRadius: 3, bottomLeadingRadius: 3, style: .continuous)
            .path(in: rect.insetBy(dx: inset, dy: inset))
    }

    func inset(by amount: CGFloat) -> NICRailShape {
        var shape = self
        shape.inset += amount
        return shape
    }
}

/// 右上角的关闭键轮廓：左下角顺着竖条斜切掉一个 5×5 的三角。
struct NICCloseShape: Shape {
    func path(in rect: CGRect) -> Path {
        let cut: CGFloat = 5
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + cut, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - cut))
        path.closeSubpath()
        return path
    }
}

private struct NICFrameModifier: ViewModifier {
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
    func nicFrame(_ rect: CGRect, alignment: Alignment = .center) -> some View {
        modifier(NICFrameModifier(rect: rect, alignment: alignment))
    }
}
