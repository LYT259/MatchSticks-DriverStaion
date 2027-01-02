import SwiftUI
import DSCore

/// FIRST Driver Station 的中间状态列（400×200）：状态灯、电压与机器人状态、计时 / 队伍 / 站位、
/// Not Ready 与大红键、模式格。它在任何页面选择下都显示，位置照官方控件坐标表摆放，
/// 所有读数都来自 DSModel 的真实状态。
///
/// 官方界面里没有鼠标急停键（急停是空格键）。这里同样不放：大红键已使能时点一下即失能，
/// 未使能时点一下请求使能；急停由全局空格键和 Mini 窗口标题栏的备用入口承担。
struct FIRSTDSMainPage: View {
    @Bindable var model: DSModel

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }
    private var practiceRunning: Bool { model.practiceActive }
    private var estopLatched: Bool { model.estopEngaged || model.remoteEstopReported }

    /// 现在能不能使能：模型放行、全局停机键可用、没有急停。真正的门禁在 DSModel 里，这里只管外观。
    private var readyToEnable: Bool {
        model.canEnable && model.stopGateAllowsEnable && !estopLatched
    }

    private var condition: FIRSTDSReadout.Condition {
        FIRSTDSReadout.condition(
            estop: model.estopEngaged, remoteEstop: model.remoteEstopReported,
            watchdogHealthy: model.watchdogHealthy, brownout: model.commConnected && model.robotStatus.brownout,
            connected: model.commConnected, radioReachable: model.radioReachable,
            hasCode: model.robotTrace.hasRobotCode, codeStarting: model.robotStatus.codeStarting,
            enabled: model.enabled, robotEnabled: model.robotStatus.enabled, mode: model.mode)
    }

    var body: some View {
        // 计时器随显示帧推进（和主窗口的练习进度同一做法）；没有在跑的计时时停住不重绘。
        TimelineView(.animation(paused: !(practiceRunning || model.enabled))) { _ in
            ZStack(alignment: .topLeading) {
                statusColumn
                batteryCard.firstDSFrame(L.batteryCard.offsetBy(dx: -L.statusColumnX, dy: 0))
                stateCard.firstDSFrame(L.stateCard.offsetBy(dx: -L.statusColumnX, dy: 0))
                timerCard.firstDSFrame(L.timerCard.offsetBy(dx: -L.statusColumnX, dy: 0))
                teamCard.firstDSFrame(L.teamCard.offsetBy(dx: -L.statusColumnX, dy: 0))
                allianceCard.firstDSFrame(L.allianceCard.offsetBy(dx: -L.statusColumnX, dy: 0))
                notReadyButton.firstDSFrame(L.notReadyButton.offsetBy(dx: -L.statusColumnX, dy: 0))
                stateButton.firstDSFrame(L.stateButton.offsetBy(dx: -L.statusColumnX, dy: 0))
                modeGrid.firstDSFrame(L.modeGrid.offsetBy(dx: -L.statusColumnX, dy: 0))
            }
            .frame(width: L.centerWidth, height: L.height, alignment: .topLeading)
        }
        .frame(width: L.centerWidth, height: L.height, alignment: .topLeading)
    }

    // MARK: 状态灯列

    /// 七行：No FMS、DS、Radio Ping、Robot Ping、Connection Status、Robot Code、Gamepad。
    private var statusRows: [(name: String, icon: FIRSTDSIcon?, on: Bool)] {
        [
            ("DS", nil, true),
            ("Radio Ping", .radioPing, model.radioReachable),
            ("Robot Ping", .robotPing, model.commConnected),
            ("Connection Status (UDP/TCP)", .connection, model.commConnected),
            ("Robot Code Status (Started/Running)", .robotCode, model.commConnected && model.robotTrace.hasRobotCode),
            ("Gamepad Connection Status", .gamepad, !model.joystickSlots.isEmpty),
        ]
    }

    private var statusColumn: some View {
        FIRSTDSCard {
            ZStack(alignment: .topLeading) {
                Text("No FMS")
                    .font(FIRSTDS.label(12, weight: .medium))
                    .foregroundStyle(FIRSTDS.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .firstDSFrame(CGRect(x: 3, y: 10, width: L.statusColumnWidth - 6, height: 16), alignment: .center)
                    .accessibilityLabel("No FMS")
                ForEach(Array(statusRows.indices), id: \.self) { index in
                    let row = statusRows[index]
                    // 第一格是 No FMS，六盏灯从第二格起，每格 25.5pt。
                    let top = L.statusFirstTop + CGFloat(index + 1) * L.statusRowPitch - L.pagesY
                    HStack(spacing: 0) {
                        if let icon = row.icon {
                            FIRSTDSIconView(icon: icon, size: 18)
                                .padding(.top, 3)
                        } else {
                            Text("DS")
                                .font(FIRSTDS.label())
                                .foregroundStyle(FIRSTDS.text)
                                .frame(width: 26, height: 16, alignment: .leading)
                                .padding(.leading, 3)
                                .padding(.top, 5)
                        }
                        Spacer(minLength: 0)
                        FIRSTDSIndicator(on: row.on)
                            .offset(y: 5)
                    }
                    .frame(width: L.statusRowWidth, height: L.statusRowHeight, alignment: .topLeading)
                    .firstDSFrame(CGRect(x: L.statusRowX - L.statusColumnX, y: top,
                                         width: L.statusRowWidth, height: L.statusRowHeight))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(row.name): \(row.on ? "On" : "Off")")
                }
            }
        }
        .firstDSFrame(CGRect(x: 0, y: L.pagesY, width: L.statusColumnWidth, height: L.pagesHeight))
    }

    // MARK: 电压与机器人状态

    private var batteryCard: some View {
        FIRSTDSCard {
            ZStack(alignment: .topLeading) {
                FIRSTDSSparkline(values: model.commConnected ? model.batteryHistory : [])
                    .frame(width: min(L.sparklineWidth, L.batteryCard.width - 57), height: L.batteryCard.height)
                Text(FIRSTDSReadout.voltage(model.commConnected ? model.batteryVolts : nil,
                                            connected: model.commConnected))
                    .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                    .foregroundStyle(FIRSTDS.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .firstDSFrame(CGRect(x: L.batteryCard.width - 56, y: 12, width: 52, height: 16), alignment: .trailing)
                    .accessibilityLabel("Battery")
            }
        }
        .firstDSSize(L.batteryCard.size)
    }

    private var stateCard: some View {
        let lines = FIRSTDSReadout.stateLines(for: condition)
        return FIRSTDSCard {
            VStack(spacing: 0) {
                Text(lines.mode)
                Text(lines.state)
            }
            .font(FIRSTDS.label())
            .foregroundStyle(FIRSTDS.text)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, 5)
        }
        .firstDSSize(L.stateCard.size)
        .accessibilityElement(children: .combine)
    }

    /// 电压小曲线：最近几秒的走势，绿色线；没有数据时是贴着卡片底部的一条绿线。
    private struct FIRSTDSSparkline: View {
        let values: [Float]

        var body: some View {
            Canvas { context, size in
                let floor = size.height - 5
                let recent = Array(values.suffix(30))
                guard recent.count >= 2,
                      let low = recent.map(Double.init).min(),
                      let high = recent.map(Double.init).max() else {
                    context.stroke(Path(from: CGPoint(x: 0, y: floor), to: CGPoint(x: size.width, y: floor)),
                                   with: .color(FIRSTDS.barOn), lineWidth: 1.5)
                    return
                }
                let span = max(high - low, 0.2)
                let points = FIRSTDSReadout.polyline(recent,
                                                     in: CGRect(x: 0, y: 1, width: size.width, height: floor - 1),
                                                     range: (low - span * 0.1)...(high + span * 0.1))
                context.stroke(Path(polyline: points), with: .color(FIRSTDS.barOn),
                               style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
            .accessibilityLabel("Battery")
        }
    }

    // MARK: 计时 / 队伍 / 站位

    private var timerCard: some View {
        FIRSTDSCard {
            HStack(spacing: 0) {
                FIRSTDSIconView(icon: .stopwatch, size: 18)
                    .frame(width: 51, height: L.timerCard.height, alignment: .leading)
                    .padding(.leading, 4)
                Text(FIRSTDSReadout.timerText(
                    practiceRemaining: practiceRunning ? model.livePracticeDisplay.remaining : nil,
                    enabledElapsed: model.enabled ? model.enabledElapsed : nil))
                    .font(FIRSTDS.mono(FIRSTDS.timerSize))
                    .foregroundStyle(FIRSTDS.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .offset(y: -1)
            }
        }
        .firstDSSize(L.timerCard.size)
        .accessibilityElement(children: .combine)
    }

    private var teamCard: some View {
        FIRSTDSCard {
            HStack(spacing: 14) {
                FIRSTDSIconView(icon: .team, size: 16)
                    .frame(width: 16, height: 12)
                Text(String(model.teamNumber))
                    .font(FIRSTDS.mono())
                    .foregroundStyle(FIRSTDS.text)
                    .lineLimit(1)
            }
            .padding(.leading, 5)
        }
        .firstDSSize(L.teamCard.size)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Team \(model.teamNumber)")
    }

    private var allianceCard: some View {
        FIRSTDSCard {
            FIRSTDSPicker(
                title: "Alliance Station",
                id: \.self,
                selection: Binding(get: { Optional(model.alliance) },
                                   set: { if let station = $0 { model.setAlliance(station) } }),
                options: [AllianceStation.red1, .red2, .red3, .blue1, .blue2, .blue3],
                label: FIRSTDSReadout.stationLabel,
                color: { _ in FIRSTDS.text },
                size: L.stationCombo.size,
                enabled: !model.enabled && !practiceRunning && !model.aiControlLocked
            )
            .firstDSFrame(CGRect(origin: CGPoint(x: L.stationCombo.minX - L.allianceCard.minX,
                                                 y: L.stationCombo.minY - L.allianceCard.minY),
                                 size: L.stationCombo.size))
        }
        .firstDSSize(L.allianceCard.size)
    }

    // MARK: Not Ready / 大红键 / 模式格

    /// 左边的小键是状态：现在不能使能就是 Not Ready，能使能就是 Ready。
    private var notReadyButton: some View {
        Text(readyToEnable ? "Ready" : "Not Ready")
            .font(FIRSTDS.label())
            .foregroundStyle(Color(sRGBHex: 0x9E9E9E))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .firstDSSize(L.notReadyButton.size)
            .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: L.cardRadius, style: .continuous))
            .help(model.enableActionExplanation)
            .accessibilityLabel(readyToEnable ? "Ready" : "Not Ready")
    }

    private var stateTitle: String {
        if model.enabled { return "Enabled" }
        if estopLatched { return "E-Stopped" }
        return "Disabled"
    }

    private var stateSymbol: String {
        if model.enabled { return "checkmark.circle" }
        if estopLatched { return "exclamationmark.circle" }
        return "stop.circle"
    }

    /// 大红键：已使能时点一下失能；未使能时点一下请求使能（能不能使能由 DSModel 的安全门决定）。
    /// 急停锁存时它只是状态，不复位急停——复位在标题栏的独立入口，要再确认。
    private var stateButton: some View {
        Button {
            if model.enabled {
                model.setEnabled(false)
            } else if !estopLatched {
                model.setEnabled(true)
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: stateSymbol)
                    .font(.system(size: 18, weight: .regular))
                Text(stateTitle)
                    .font(FIRSTDS.label())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .foregroundStyle(FIRSTDS.text)
            .firstDSSize(L.stateButton.size)
            .background(model.enabled ? FIRSTDS.enableOn : FIRSTDS.disableIdle,
                        in: RoundedRectangle(cornerRadius: L.cardRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: L.cardRadius, style: .continuous))
        }
        .buttonStyle(FIRSTDSPlainButtonStyle())
        .disabled(!model.enabled && (!readyToEnable || estopLatched))
        .help(model.enableActionExplanation)
        .accessibilityLabel(stateTitle)
    }

    private var modeTilesLocked: Bool { model.enabled || practiceRunning || model.aiControlLocked }

    /// 模式格：Tele / Auto / Util / Match 四块，选中的是蓝色。
    private var modeGrid: some View {
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                modeTile("Tele", active: model.mode == .teleoperated && !practiceRunning) { choose(.teleoperated) }
                modeTile("Auto", active: model.mode == .autonomous && !practiceRunning) { choose(.autonomous) }
            }
            HStack(spacing: 2) {
                modeTile("Util", active: model.mode == .test && !practiceRunning) { choose(.test) }
                Button {
                    // 不用 .disabled（会把格子的底色压暗，就不再是官方的灰）：使能、练习赛或 AI 控制进行中不点；
                    // 急停、全局停机键、未连接这些由模型自己拦，并把拒绝原因记进日志。
                    guard !(practiceRunning || model.enabled) else { return }
                    guard !model.aiControlLocked else { return }
                    model.startPractice()
                } label: {
                    tileLabel("Match", dimmed: model.aiControlLocked)
                        .background(practiceRunning ? FIRSTDS.tileSelected : FIRSTDS.button)
                }
                .buttonStyle(.plain)
                // 点不点得动与提示文字跟模型同一道门（未连接 / 远端急停 / 心跳异常 / Timeout / AI 控制也算）。
                .accessibilityRespondsToUserInteraction(model.canStartPractice)
                .help(model.canStartPractice ? tr("开始练习赛") : model.practiceStartRefusal)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func modeTile(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            guard !modeTilesLocked else { return }
            action()
        } label: {
            tileLabel(title, dimmed: model.aiControlLocked)
                .background(active ? FIRSTDS.tileSelected : FIRSTDS.button)
        }
        .buttonStyle(.plain)
        .accessibilityRespondsToUserInteraction(!modeTilesLocked)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(model.aiControlLocked ? model.enableExplanation : title)
    }

    private func tileLabel(_ title: String, dimmed: Bool = false) -> some View {
        Text(title)
            .font(FIRSTDS.label())
            .foregroundStyle(dimmed ? FIRSTDS.dim : FIRSTDS.text)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .firstDSSize(L.modeTile)
            .contentShape(Rectangle())
    }

    /// 切模式：模型会先失能再切；外层页面接住回调，把对应组选中的 OpMode 交给模型。
    private func choose(_ mode: NIMode) {
        model.setMode(mode)
        onModeChosen?(mode)
    }

    /// 外层页面用它接住「用户点了 Tele / Auto / Util」，把对应组的 OpMode 选中。
    var onModeChosen: ((NIMode) -> Void)? = nil
}

/// 全局停机键不可用（或急停锁存、界面心跳异常、AI 控制锁定）时的说明条：完整显示拒绝原因，
/// 停机门没就绪时给「权限与帮助」入口。
struct FIRSTDSEnableGateNotice: View {
    let model: DSModel
    var openPermissions: () -> Void = {}

    static func activeExplanation(for model: DSModel) -> String {
        if !model.commConnected && !model.estopEngaged && !model.remoteEstopReported
            && model.watchdogHealthy && !model.stopGateAllowsEnable {
            return model.globalStopExplanation
        }
        return model.enableExplanation
    }

    static func showsPermissionsAction(for model: DSModel) -> Bool {
        !model.stopGateAllowsEnable && activeExplanation(for: model) == model.globalStopExplanation
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(FIRSTDS.error)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(Self.activeExplanation(for: model))
                .font(FIRSTDS.label(12))
                .foregroundStyle(FIRSTDS.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if Self.showsPermissionsAction(for: model) {
                Button(tr("权限与帮助"), action: openPermissions)
                    .buttonStyle(.plain)
                    .font(FIRSTDS.label(12, weight: .medium))
                    .foregroundStyle(FIRSTDS.text)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FIRSTDS.control, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: FIRSTDS.Layout.cardRadius, style: .continuous)
            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

/// 图表卡片：图例一行 + 双纵轴（左 0–16 V、右 0–100 %）+ 曲线。曲线：电压黄、丢包橙、CPU 红。
/// Ping 一路模型里没有数据，只画图例。卡片高 190，宽随窗口变化。
struct FIRSTDSChart: View {
    let battery: [Float]
    let lostPackets: [Double]
    let cpu: [Double]
    var width: CGFloat = FIRSTDS.Layout.pagesWidth

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    var body: some View {
        ZStack(alignment: .topLeading) {
            FIRSTDSIconView(icon: .leftArrow, size: 16, tint: FIRSTDS.text)
                .frame(width: 16, height: 15)
                .firstDSFrame(L.chartLegend, in: L.secondaryPageRect)
            Text("Battery")
                .font(FIRSTDS.label(weight: .bold))
                .foregroundStyle(FIRSTDS.seriesBattery)
                .lineLimit(1)
                .fixedSize()
                .firstDSFrame(L.chartLegend.offsetBy(dx: 25, dy: 0), in: L.secondaryPageRect)
            HStack(spacing: 6) {
                Text("Lost Packets").foregroundStyle(FIRSTDS.seriesLostPackets)
                Text("Ping").foregroundStyle(FIRSTDS.seriesPing)
                Text("CPU").foregroundStyle(FIRSTDS.seriesCPU)
            }
            .font(FIRSTDS.label(weight: .bold))
            .lineLimit(1)
            .fixedSize()
            .firstDSFrame(L.chartLegend.offsetBy(dx: 118, dy: 0), in: L.secondaryPageRect)
            FIRSTDSIconView(icon: .rightArrow, size: 16, tint: FIRSTDS.text)
                .frame(width: 16, height: 15)
                .firstDSFrame(CGRect(x: width - 70, y: 0, width: 16, height: 15))
            chartCanvas
                .frame(width: width, height: L.pagesHeight)
        }
        .frame(width: width, height: L.pagesHeight, alignment: .topLeading)
        .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: L.cardRadius, style: .continuous))
    }

    private var chartCanvas: some View {
        Canvas { context, size in
            // 绘图区：离卡片左缘 51、顶边 21，右侧对称留 51；下面留横轴刻度。
            let leading = L.chartPlot.minX - L.secondaryPageRect.minX
            let plot = CGRect(x: leading, y: L.chartPlot.minY - L.pagesY,
                              width: size.width - 2 * leading, height: L.chartPlot.height)
            let axis = FIRSTDS.tick
            var frame = Path()
            frame.addPath(Path(from: CGPoint(x: plot.minX, y: plot.minY), to: CGPoint(x: plot.maxX, y: plot.minY)))
            frame.addPath(Path(from: CGPoint(x: plot.minX, y: plot.minY), to: CGPoint(x: plot.minX, y: plot.maxY)))
            frame.addPath(Path(from: CGPoint(x: plot.maxX, y: plot.minY), to: CGPoint(x: plot.maxX, y: plot.maxY)))
            frame.addPath(Path(from: CGPoint(x: plot.minX, y: plot.maxY), to: CGPoint(x: plot.maxX, y: plot.maxY)))
            context.stroke(frame, with: .color(axis), lineWidth: 1)

            // 纵轴刻度：每 1.6 一大格，一大格十小格；左轴 0…16，右轴 0…100。
            let divisions = 100
            for i in 0...divisions {
                let y = plot.maxY - CGFloat(i) / CGFloat(divisions) * plot.height
                let major = i % 10 == 0
                let length: CGFloat = major ? 8 : 5
                var ticks = Path()
                ticks.addPath(Path(from: CGPoint(x: plot.minX - 1, y: y), to: CGPoint(x: plot.minX - 1 - length, y: y)))
                ticks.addPath(Path(from: CGPoint(x: plot.maxX + 1, y: y), to: CGPoint(x: plot.maxX + 1 + length, y: y)))
                context.stroke(ticks, with: .color(axis), lineWidth: 1)
                if major {
                    let left = context.resolve(Text(FIRSTDSReadout.axisText(FIRSTDSReadout.batteryAxisValues[i / 10]))
                        .font(FIRSTDS.mono(10)).foregroundStyle(FIRSTDS.axisLabel))
                    context.draw(left, at: CGPoint(x: plot.minX - 14, y: y), anchor: .trailing)
                    let right = context.resolve(Text(FIRSTDSReadout.axisText(FIRSTDSReadout.percentAxisValues[i / 10]))
                        .font(FIRSTDS.mono(10)).foregroundStyle(FIRSTDS.axisLabel))
                    context.draw(right, at: CGPoint(x: plot.maxX + 12, y: y), anchor: .leading)
                }
            }
            // 横轴刻度：每 7.2 一小格，每五小格一大格。
            var bottomTicks = Path()
            var index = 0
            var x = plot.minX
            while x <= plot.maxX + 0.5 {
                let length: CGFloat = index % 5 == 0 ? 11 : 6
                bottomTicks.addPath(Path(from: CGPoint(x: x, y: plot.maxY), to: CGPoint(x: x, y: plot.maxY + length)))
                x += 7.2
                index += 1
            }
            context.stroke(bottomTicks, with: .color(axis), lineWidth: 1)

            // 曲线：最后一个样本在最右。
            func stroke<S: Sequence>(_ values: S, range: ClosedRange<Double>, color: Color) where S.Element: BinaryFloatingPoint {
                let points = FIRSTDSReadout.polyline(values, in: plot, range: range)
                guard points.count >= 2 else { return }
                context.stroke(Path(polyline: points), with: .color(color),
                               style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
            }
            stroke(lostPackets, range: 0...100, color: FIRSTDS.seriesLostPackets)
            stroke(cpu, range: 0...100, color: FIRSTDS.seriesCPU)
            stroke(battery, range: 0...16, color: FIRSTDS.seriesBattery)
        }
        .accessibilityLabel("Battery, Lost Packets, CPU")
    }
}
