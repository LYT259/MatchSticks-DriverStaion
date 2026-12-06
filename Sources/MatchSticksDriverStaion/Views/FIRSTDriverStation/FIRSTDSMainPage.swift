import SwiftUI
import DSCore

/// FIRST Driver Station 主界面（OpModes 页）。
///
/// 布局按官方主界面截图的坐标逐块摆放：左起三组 OpMode 下拉、状态灯卡片与 E-Stop、刷新、
/// 链路状态卡片、电压与机器人状态、模式格；下面一行是计时 / 联盟站位、队伍与地址、Enable / Disable；
/// 最右是图表卡片，吃掉整幅宽度多出来的部分。所有读数都来自 DSModel 的真实状态。
struct FIRSTDSMainPage<Trailing: View>: View {
    @Bindable var model: DSModel
    let refresh: RobotRefreshFlow
    var openPermissions: () -> Void = {}
    /// 右栏选中的那一页（图表 / 清单 / 告警），由外层传进来，占余下的宽度。
    @ViewBuilder let trailing: () -> Trailing
    /// 三组 OpMode 各自记住的选择（我们的模型一次只携带一个 OpMode，切到哪一组就把哪一组的选择交给它）。
    @State private var autoChoice: MRCOpModeInfo?
    @State private var teleChoice: MRCOpModeInfo?
    @State private var utilChoice: MRCOpModeInfo?

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    private var practiceRunning: Bool { model.practiceActive }

    var body: some View {
        // 计时器随显示帧推进（和主窗口的练习进度同一做法）；没有在跑的计时时停住不重绘。
        TimelineView(.animation(paused: !(practiceRunning || model.enabled))) { _ in
            HStack(alignment: .top, spacing: 0) {
                leftPart
                trailingWithGateNotice
                    .padding(.leading, L.chartGapLeading)
                    .padding(.trailing, L.chartGapTrailing)
            }
            .padding(.top, L.contentInset)
            .padding(.leading, L.contentInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { syncOpModeChoices() }
        .onChange(of: model.selectedOpModeHash) { _, _ in adoptModelOpMode() }
        .onChange(of: model.opModes) { _, _ in syncOpModeChoices() }
    }

    // MARK: 左侧固定宽度的部分

    private var trailingWithGateNotice: some View {
        VStack(spacing: 6) {
            if !model.enabled && !model.enableExplanation.isEmpty {
                FIRSTDSEnableGateNotice(model: model, openPermissions: openPermissions)
            }
            trailing()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var leftPart: some View {
        ZStack(alignment: .topLeading) {
            topRow
            bottomRow
                .offset(x: L.timerCardLeading, y: L.bottomRowTop)
            transitionLine
                .frame(width: L.transitionLineWidth, alignment: .leading)
                .offset(x: L.transitionLineLeading, y: L.transitionLineTop)
        }
        .frame(width: L.fixedPartWidth, alignment: .topLeading)
    }

    private var topRow: some View {
        HStack(alignment: .top, spacing: 0) {
            opModeColumn.frame(width: L.opModeWidth)
            statusColumn
                .frame(width: L.statusCardWidth)
                .padding(.leading, L.statusCardGap)
            FIRSTDSSquareButton(icon: .refresh, size: CGSize(width: L.refreshWidth, height: L.refreshHeight),
                                tint: FIRSTDS.muted,
                                help: tr("刷新机器人连接")) {
                refresh.request()
            }
            .rotationEffect(.degrees(refresh.isRefreshing ? 360 : 0))
            .animation(refresh.isRefreshing ? .linear(duration: 0.8).repeatForever(autoreverses: false) : .default,
                       value: refresh.generation)
            .disabled(model.commConnected)
            .padding(.leading, L.refreshGap)
            .padding(.top, 0.5)
            linkColumn
                .frame(width: L.linkCardWidth)
                .padding(.leading, L.refreshGap)
            batteryColumn
                .frame(width: L.batteryColumnWidth)
                .padding(.leading, 0.5)
            modeGrid
                .padding(.leading, L.modeGridGap)
        }
    }

    // MARK: OpMode 三组

    private var opModeColumn: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(OpModeGroup.allCases.enumerated()), id: \.element) { index, group in
                opModeGroup(group)
                    .offset(y: L.opModeGroupPitch * CGFloat(index))
            }
        }
        .frame(width: L.opModeWidth, height: L.opModeGroupPitch * 2 + L.opModeFirstFieldTop + L.fieldHeight,
               alignment: .topLeading)
    }

    private func opModeGroup(_ group: OpModeGroup) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(group.title)
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.text)
                .frame(height: L.opModeFirstFieldTop - L.opModeLabelTop, alignment: .topLeading)
            FIRSTDSPicker(
                title: group.title,
                id: \.hash,
                selection: group.binding(for: self),
                options: group.opModes(in: model.opModes),
                label: FIRSTDSReadout.opModeLabel,
                color: { FIRSTDSReadout.color(argb: $0.textColor) },
                size: CGSize(width: L.opModeWidth, height: L.fieldHeight)
            )
        }
    }

    // MARK: 状态灯卡片 + E-Stop

    private var statusColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            FIRSTDSCard {
                VStack(alignment: .leading, spacing: 0) {
                    statusRow(.radio, active: model.commConnected)
                    statusRow(.robot, active: model.commConnected && model.robotTrace.hasRobotCode)
                    statusRow(.joysticks, active: !model.joystickSlots.isEmpty)
                }
                .padding(.top, L.barTopInset)
                .padding(.leading, 3.5)
                .padding(.trailing, 5.5)
            }
            .frame(width: L.statusCardWidth, height: L.statusCardHeight)

            // 锁定态只压暗、不再充当复位：急停方块上连点（或连按）绝不能解除锁存。
            // 复位走横幅上的独立控件或 Esc + I，与应用其余界面一致。
            FIRSTDSSquareButton(icon: .estop, size: L.estopSize,
                                disabled: model.estopEngaged, help: tr("急停"),
                                action: model.triggerEstop)
            .padding(.top, L.estopTop - L.statusCardHeight)
            .padding(.leading, 0.5)
        }
    }

    private func statusRow(_ icon: FIRSTDSIcon, active: Bool) -> some View {
        HStack(spacing: 0) {
            FIRSTDSIconView(icon: icon, size: 23)
                .frame(width: 26.5, alignment: .leading)
            Spacer(minLength: 0)
            FIRSTDSBar(on: active)
                .frame(width: 44)
        }
        .frame(height: L.barRowPitch)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(statusName(icon)): \(active ? "On" : "Off")")
    }

    private func statusName(_ icon: FIRSTDSIcon) -> String {
        switch icon {
        case .radio: return "Communications"
        case .robot: return "Robot Code"
        case .joysticks: return "Joysticks"
        default: return ""
        }
    }

    // MARK: 链路状态卡片（发送 / 接收 / 手柄）

    private var linkColumn: some View {
        FIRSTDSCard {
            VStack(alignment: .leading, spacing: 0) {
                linkRow(leading: .icon(.transfer), active: model.commConnected)
                linkRow(leading: .digits, active: model.commConnected)
                linkRow(leading: .icon(.gamepad), active: !model.joystickSlots.isEmpty)
            }
            .padding(.top, L.barTopInset)
            .padding(.leading, 7.5)
            .padding(.trailing, 10)
        }
        .frame(width: L.linkCardWidth, height: L.statusCardHeight)
    }

    private enum LinkLeading {
        case icon(FIRSTDSIcon), digits
    }

    private func linkRow(leading: LinkLeading, active: Bool) -> some View {
        HStack(spacing: 0) {
            Group {
                switch leading {
                case .icon(let icon):
                    FIRSTDSIconView(icon: icon, size: 19)
                case .digits:
                    VStack(spacing: -3) {
                        Text("01").font(FIRSTDS.mono(10.5))
                        Text("10").font(FIRSTDS.mono(10.5))
                    }
                    .foregroundStyle(FIRSTDS.text)
                }
            }
            .frame(width: 22, alignment: .leading)
            Spacer(minLength: 0)
            FIRSTDSBar(on: active)
        }
        .frame(height: L.barRowPitch)
    }

    // MARK: 电压与机器人状态

    private var batteryColumn: some View {
        VStack(spacing: 5) {
            FIRSTDSCard {
                HStack(spacing: 0) {
                    FIRSTDSSparkline(values: model.commConnected ? model.batteryHistory : [])
                        .frame(width: 47)
                    Spacer(minLength: 0)
                    Text(FIRSTDSReadout.voltage(model.commConnected ? model.batteryVolts : nil,
                                                connected: model.commConnected))
                        .font(FIRSTDS.mono(FIRSTDS.voltageSize))
                        .foregroundStyle(FIRSTDS.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.trailing, 8.5)
                        // 官方的电压读数略高于卡片几何中心。
                        .offset(y: -2.5)
                }
            }
            .frame(width: L.batteryColumnWidth, height: L.sparklineHeight)

            // 机器人回传的急停与本地锁存同样读 E-Stopped。
            let lines = FIRSTDSReadout.stateLines(mode: model.mode, enabled: model.enabled,
                                                  estop: model.estopEngaged || model.remoteEstopReported)
            FIRSTDSCard {
                VStack(spacing: -0.6) {
                    Text(lines.mode)
                    Text(lines.state)
                }
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: 1)
            }
            .frame(width: L.batteryColumnWidth, height: L.stateBoxHeight)
            .accessibilityElement(children: .combine)
        }
    }

    /// 电压小曲线：最近几秒的走势，绿色线加向下渐隐的填充。
    private struct FIRSTDSSparkline: View {
        let values: [Float]

        var body: some View {
            Canvas { context, size in
                let recent = Array(values.suffix(30))
                let low = recent.min().map(Double.init) ?? 0
                let high = recent.max().map(Double.init) ?? 1
                let span = max(high - low, 0.2)
                let points = FIRSTDSReadout.polyline(recent,
                                                     in: CGRect(x: 0, y: 2, width: size.width, height: size.height - 4),
                                                     range: (low - span * 0.1)...(high + span * 0.1))
                guard points.count >= 2, let first = points.first, let last = points.last else {
                    let baseline = Path(from: CGPoint(x: 0, y: size.height - 2), to: CGPoint(x: size.width, y: size.height - 2))
                    context.stroke(baseline, with: .color(FIRSTDS.barOn), lineWidth: 1.5)
                    return
                }
                var fill = Path(polyline: points)
                fill.addLine(to: CGPoint(x: last.x, y: size.height))
                fill.addLine(to: CGPoint(x: first.x, y: size.height))
                fill.closeSubpath()
                context.fill(fill, with: .linearGradient(
                    Gradient(colors: [FIRSTDS.barOn.opacity(0.55), FIRSTDS.barOn.opacity(0)]),
                    startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: 0, y: size.height)))
                context.stroke(Path(polyline: points), with: .color(FIRSTDS.barOn),
                               style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
            .accessibilityLabel("Battery")
        }
    }

    // MARK: 模式格

    private var modeGrid: some View {
        // 官方结构：#2B2B2B 卡片（125.5×82）里留 5pt 边，内部才是 115.5×72 的灰色格，Match 占右下角。
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: L.modeGridInset, style: .continuous)
                .fill(FIRSTDS.button)
            UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 0,
                                   bottomTrailingRadius: L.modeGridInset, topTrailingRadius: 0,
                                   style: .continuous)
                .fill(FIRSTDS.accent)
                .frame(width: (L.modeGridWidth - L.modeGridInset * 2) / 2,
                       height: (L.modeGridHeight - L.modeGridInset * 2) / 2)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    modeTile("Tele", active: model.mode == .teleoperated && !practiceRunning) { choose(.teleoperated) }
                    modeTile("Auto", active: model.mode == .autonomous && !practiceRunning) { choose(.autonomous) }
                }
                HStack(spacing: 0) {
                    modeTile("Util", active: model.mode == .test && !practiceRunning) { choose(.test) }
                    Button { model.startPractice() } label: {
                        tileLabel("Match")
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canStartPractice)
                    .help(model.canStartPractice ? tr("开始练习赛") : model.practiceStartRefusal)
                }
            }
        }
        .frame(width: L.modeGridWidth - L.modeGridInset * 2, height: L.modeGridHeight - L.modeGridInset * 2)
        .padding(L.modeGridInset)
        .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .frame(width: L.modeGridWidth, height: L.modeGridHeight)
    }

    private func modeTile(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            tileLabel(title)
        }
        .buttonStyle(.plain)
        .disabled(model.enabled || practiceRunning)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func tileLabel(_ title: String) -> some View {
        Text(title)
            .font(FIRSTDS.label())
            .foregroundStyle(FIRSTDS.text)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
    }

    // MARK: 第二行：计时 / 联盟站位 / 队伍 / Enable / Disable

    private var bottomRow: some View {
        ZStack(alignment: .topLeading) {
            // 计时卡
            FIRSTDSCard {
                HStack(spacing: 0) {
                    FIRSTDSIconView(icon: .stopwatch, size: 19)
                        .padding(.leading, 6.5)
                    Text(FIRSTDSReadout.timerDigits(
                        practiceRemaining: practiceRunning ? model.livePracticeDisplay.remaining : nil,
                        enabledElapsed: model.enabled ? model.enabledElapsed : nil))
                        .font(FIRSTDS.mono(FIRSTDS.timerDigitsSize))
                        .foregroundStyle(FIRSTDS.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.leading, 4)
                    Spacer(minLength: 0)
                    FIRSTDSPicker(
                        title: "Alliance Station",
                        id: \.self,
                        selection: Binding(get: { model.alliance }, set: { if let station = $0 { model.setAlliance(station) } }),
                        options: [AllianceStation.red1, .red2, .red3, .blue1, .blue2, .blue3],
                        label: FIRSTDSReadout.stationLabel,
                        color: { _ in FIRSTDS.text },
                        size: CGSize(width: 85, height: 30),
                        enabled: !model.enabled && !model.practiceActive
                    )
                    .padding(.trailing, 3.5)
                }
            }
            .frame(width: L.timerCardWidth, height: L.timerCardHeight)

            // 队伍 / 地址卡；练习赛的自动阶段换成 A-Stop
            Group {
                if practiceRunning && model.practicePhase == .autonomous {
                    FIRSTDSBigButton(title: "A-Stop", fill: FIRSTDS.aStop, help: tr("停止练习（A-Stop）")) {
                        model.aStop()
                    }
                } else {
                    FIRSTDSCard {
                        VStack(spacing: -1.35) {
                            Text("Team: \(model.teamNumber > 0 ? String(model.teamNumber) : "—")")
                            Text("IP: \(model.commConnected ? model.connectionDetail : "—")")
                        }
                        .font(FIRSTDS.mono(FIRSTDS.teamSize))
                        .foregroundStyle(FIRSTDS.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .offset(y: 1)
                    }
                }
            }
            .frame(width: L.timerCardWidth, height: L.teamCardHeight)
            .offset(y: L.teamCardTop - L.bottomRowTop)

            bigCard(leading: L.enableCardLeading - L.timerCardLeading, width: L.enableCardWidth) {
                FIRSTDSBigButton(
                    title: model.enabled ? "Enabled" : "Enable",
                    fill: model.enabled ? FIRSTDS.enableOn : FIRSTDS.enableIdle,
                    disabled: !model.enabled && (!model.canEnable || model.remoteEstopReported),
                    help: model.enableActionExplanation
                ) {
                    model.setEnabled(true)
                }
            }

            bigCard(leading: L.enableCardLeading - L.timerCardLeading + L.enableCardWidth - 0.5, width: L.disableCardWidth) {
                FIRSTDSBigButton(
                    title: model.enabled ? "Tap To Disable" : "Disabled",
                    fill: model.enabled ? FIRSTDS.disableOn : FIRSTDS.disableIdle,
                    help: tr("失能机器人")
                ) {
                    model.setEnabled(false)
                }
            }
        }
    }

    private func bigCard<Content: View>(leading: CGFloat, width: CGFloat,
                                        @ViewBuilder content: @escaping () -> Content) -> some View {
        FIRSTDSCard {
            content()
                .padding(L.bigButtonInset)
        }
        .frame(width: width, height: L.bigCardHeight)
        .offset(x: leading)
    }

    /// 「Auto Mode 3⟶Tele Op Mode 2」：当前选中的自动与遥控 OpMode 名字。
    @ViewBuilder private var transitionLine: some View {
        let auto = autoChoice?.name
        let tele = teleChoice?.name
        if auto != nil || tele != nil {
            Text("\(auto ?? "—")⟶\(tele ?? "—")")
                .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: OpMode 分组与模式切换

    private enum OpModeGroup: CaseIterable {
        case autonomous, teleoperated, utility

        var title: String {
            switch self {
            case .autonomous: return "Autonomous OpMode"
            case .teleoperated: return "TeleOperated OpMode"
            case .utility: return "Utility OpMode"
            }
        }

        var mode: NIMode {
            switch self {
            case .autonomous: return .autonomous
            case .teleoperated: return .teleoperated
            case .utility: return .test
            }
        }

        func opModes(in all: [MRCOpModeInfo]) -> [MRCOpModeInfo] {
            all.filter { matches($0.group) }
        }

        private func matches(_ group: String) -> Bool {
            let lower = group.lowercased()
            switch self {
            case .autonomous: return lower.contains("auto")
            case .teleoperated: return lower.contains("tele")
            case .utility: return !lower.contains("auto") && !lower.contains("tele")
            }
        }

        /// 下拉框按 OpMode 的 hash 认选项；写回时按 hash 找回完整的 OpMode。
        @MainActor
        func binding(for page: FIRSTDSMainPage) -> Binding<UInt64?> {
            let all = page.model.opModes
            func lookup(_ hash: UInt64?) -> MRCOpModeInfo? {
                hash.flatMap { target in all.first { $0.hash == target } }
            }
            switch self {
            case .autonomous:
                return Binding(get: { page.autoChoice?.hash }, set: { page.autoChoice = lookup($0) })
            case .teleoperated:
                return Binding(get: { page.teleChoice?.hash }, set: { page.teleChoice = lookup($0) })
            case .utility:
                return Binding(get: { page.utilChoice?.hash }, set: { page.utilChoice = lookup($0) })
            }
        }
    }

    /// 模型里当前携带的 OpMode 归到对应的一组（首次打开或模型被别处改动时）。
    /// 打开页面或 OpMode 列表变化时：先认领模型当前携带的 OpMode，再给还没有选择的组各补一个默认值
    /// （该组的第一个），和官方一样三个下拉框总有内容。
    private func syncOpModeChoices() {
        adoptModelOpMode()
        for group in OpModeGroup.allCases {
            let options = group.opModes(in: model.opModes)
            guard let first = options.first else { continue }
            let current: MRCOpModeInfo?
            switch group {
            case .autonomous: current = autoChoice
            case .teleoperated: current = teleChoice
            case .utility: current = utilChoice
            }
            if current == nil || !options.contains(where: { $0.hash == current?.hash }) {
                switch group {
                case .autonomous: autoChoice = first
                case .teleoperated: teleChoice = first
                case .utility: utilChoice = first
                }
            }
        }
    }

    private func adoptModelOpMode() {
        guard let current = model.opModes.first(where: { $0.hash == model.selectedOpModeHash }) else { return }
        switch current.group.lowercased() {
        case let g where g.contains("auto"): autoChoice = current
        case let g where g.contains("tele"): teleChoice = current
        default: utilChoice = current
        }
    }

    private func choose(_ mode: NIMode) {
        model.setMode(mode)
        let choice: MRCOpModeInfo?
        switch mode {
        case .autonomous: choice = autoChoice
        case .teleoperated: choice = teleChoice
        case .test: choice = utilChoice
        }
        if let choice { model.selectOpMode(choice) }
    }
}

struct FIRSTDSEnableGateNotice: View {
    let model: DSModel
    var openPermissions: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(FIRSTDS.aStop)
                .accessibilityHidden(true)
            Text(model.enableExplanation)
                .font(FIRSTDS.label(11))
                .foregroundStyle(FIRSTDS.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !model.stopGateAllowsEnable {
                noticeButton(tr("权限与帮助"), action: openPermissions)
            }
            if model.estopEngaged {
                noticeButton(tr("复位急停")) { model.resetEstop() }
                    .help(tr("先请求重启机器人程序；若急停锁存未解除，请在 roboRIO 上重启控制器（Reboot）。快捷键：Esc + I。"))
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FIRSTDS.control, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.cardRadius))
        .accessibilityElement(children: .contain)
    }

    /// 横幅右侧的操作按钮（权限与帮助 / 复位急停）。
    private func noticeButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(FIRSTDS.label(11, weight: .medium))
            .foregroundStyle(FIRSTDS.text)
            .padding(6)
            .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: 6))
    }
}

/// 图表卡片：图例一行 + 双纵轴（左 0–16 V、右 0–100 %）+ 曲线。曲线：电压黄、丢包橙、CPU 红。
struct FIRSTDSChart: View {
    let battery: [Float]
    let lostPackets: [Double]
    let cpu: [Double]

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 图例行只占 11.5pt，画布从卡片顶边下 11.5pt 开始；绘图区在画布里再下移 7pt，
            // 顶边格线仍落在卡片顶边下 18.5pt（和官方一致），最上面一格的刻度值得以完整画出。
            legend
                .frame(height: 11.5, alignment: .topLeading)
            chartCanvas
        }
        .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.cardRadius, style: .continuous))
    }

    private var legend: some View {
        HStack(spacing: 0) {
            Text("Battery").foregroundStyle(FIRSTDS.seriesBattery)
                .padding(.trailing, 11.5)
            Rectangle()
                .fill(FIRSTDS.tick)
                .frame(width: 18, height: 1)
                .padding(.trailing, 27)
            Text("Lost Packets").foregroundStyle(FIRSTDS.seriesLostPackets)
                .padding(.trailing, 7)
            Text("Ping").foregroundStyle(FIRSTDS.seriesPing)
                .padding(.trailing, 6.5)
            Text("CPU").foregroundStyle(FIRSTDS.seriesCPU)
        }
        .font(FIRSTDS.label(12, weight: .bold))
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, 49.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    private var chartCanvas: some View {
        Canvas { context, size in
            // 左侧刻度文字占 30，右侧占 34；图下方留出横轴刻度。
            let plot = CGRect(x: 30, y: 7, width: max(1, size.width - 64), height: max(1, size.height - 46.5 - 7))
            let axis = FIRSTDS.tick
            var lines = Path()
            lines.addPath(Path(from: CGPoint(x: plot.minX, y: plot.minY), to: CGPoint(x: plot.maxX, y: plot.minY)))
            lines.addPath(Path(from: CGPoint(x: plot.minX, y: plot.minY), to: CGPoint(x: plot.minX, y: plot.maxY)))
            lines.addPath(Path(from: CGPoint(x: plot.maxX, y: plot.minY), to: CGPoint(x: plot.maxX, y: plot.maxY)))
            lines.addPath(Path(from: CGPoint(x: plot.minX, y: plot.maxY), to: CGPoint(x: plot.maxX, y: plot.maxY)))
            context.stroke(lines, with: .color(axis), lineWidth: 0.75)

            // 纵轴刻度：每格 5 小格（左轴 1.6 一大格 → 0.32 一小格；右轴 10 → 2）。
            let divisions = 50
            for i in 0...divisions {
                let y = plot.maxY - CGFloat(i) / CGFloat(divisions) * plot.height
                let major = i % 5 == 0
                let length: CGFloat = major ? 6 : 3
                var ticks = Path()
                ticks.addPath(Path(from: CGPoint(x: plot.minX, y: y), to: CGPoint(x: plot.minX - length, y: y)))
                ticks.addPath(Path(from: CGPoint(x: plot.maxX, y: y), to: CGPoint(x: plot.maxX + length, y: y)))
                context.stroke(ticks, with: .color(axis), lineWidth: 0.75)
                if major {
                    let leftValue = FIRSTDSReadout.batteryAxisValues[i / 5]
                    let rightValue = FIRSTDSReadout.percentAxisValues[i / 5]
                    let left = context.resolve(Text(FIRSTDSReadout.axisText(leftValue)).font(FIRSTDS.mono(FIRSTDS.smallMonoSize)).foregroundStyle(FIRSTDS.axisLabel))
                    context.draw(left, at: CGPoint(x: plot.minX - 9, y: y), anchor: .trailing)
                    let right = context.resolve(Text(FIRSTDSReadout.axisText(rightValue)).font(FIRSTDS.mono(FIRSTDS.smallMonoSize)).foregroundStyle(FIRSTDS.axisLabel))
                    context.draw(right, at: CGPoint(x: plot.maxX + 9, y: y), anchor: .leading)
                }
            }
            // 横轴刻度
            var bottomTicks = Path()
            var x = plot.minX
            while x <= plot.maxX + 0.5 {
                bottomTicks.addPath(Path(from: CGPoint(x: x, y: plot.maxY), to: CGPoint(x: x, y: plot.maxY + 5)))
                x += 12.6
            }
            context.stroke(bottomTicks, with: .color(axis), lineWidth: 0.75)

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

