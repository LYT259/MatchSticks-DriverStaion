import SwiftUI
import DSCore

struct OperationView: View {
    let model: DSModel
    var openPermissions: () -> Void = {}
    @State private var confirmReboot = false
    @State private var confirmRestart = false
    @State private var hoveredMode: NIMode?
    @FocusState private var focusedMode: NIMode?

    private var modeLocked: Bool {
        model.enabled || model.practiceActive || model.aiControlLocked
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // 上排两栏：左驾驶（模式 + 联盟站位）/ 右练习赛 + 机器人维护；两栏底边齐平，
                // 比赛时间线不进栏，整幅横条单独占一行（见下方时间线面板）。
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 18) {
                        DSPanel(title: tr("驾驶模式"), fillHeight: true) {
                            VStack(spacing: 8) {
                                modeRow(.teleoperated, title: tr("遥控"), detail: tr("用手柄直接控制机器人"), symbol: "gamecontroller")
                                modeRow(.autonomous, title: tr("自动"), detail: tr("运行机器人预设的自动程序"), symbol: "point.topleft.down.to.point.bottomright.curvepath")
                                modeRow(.test, title: tr("测试"), detail: tr("调试机器人程序中的测试功能"), symbol: "wrench.and.screwdriver")
                            }
                            .disabled(model.enabled || model.practiceActive || model.aiControlLocked)
                            if model.protocolKind == .mrc {
                                Divider()
                                opModePicker
                            }
                        }
                        DSPanel(title: tr("联盟站位")) {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .top, spacing: 12) {
                                    blueAllianceGroup
                                    redAllianceGroup
                                }
                                VStack(alignment: .leading, spacing: 12) {
                                    blueAllianceGroup
                                    redAllianceGroup
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .reportLayoutFrame(.operationLeftColumn)
                    VStack(alignment: .leading, spacing: 18) {
                        DSPanel(title: tr("练习赛"), fillHeight: true) {
                            VStack(alignment: .leading, spacing: 14) {
                                PracticeDurationCards(model: model)
                                // 说明与开始按钮的禁用态同源；运行中 / 练习中不挂横幅。
                                // 仅当全局急停监听未就绪为当前首要阻断原因时展示「权限与帮助」入口，
                                // 避免急停锁存或离线状态下紧邻显示无关的权限按钮。
                                if !model.practiceActive && !model.enabled && !model.practiceStartRefusal.isEmpty {
                                    if model.isGlobalStopGatePrimaryBlocker && !model.timeoutActive && !model.aiControlLocked {
                                        MiniEnableGateNotice(model: model,
                                            explanation: model.practiceStartRefusal,
                                            openPermissions: openPermissions)
                                    } else {
                                        Text(model.practiceStartRefusal)
                                            .font(.system(size: 11))
                                            .foregroundStyle(DSTheme.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(maxWidth: 300, alignment: .leading)
                                    }
                                }
                                if model.practicePhase != .idle {
                                    // 进度条与剩余文本随显示帧连续推进（同一时钟外推，不随 0.1s tick 跳格）；
                                    // 练习结束后暂停时间线，不再逐帧重绘。
                                    TimelineView(.animation(paused: !model.practiceActive)) { _ in
                                        let display = model.livePracticeDisplay
                                        VStack(alignment: .leading, spacing: 8) {
                                            HStack {
                                                Text(model.practicePhase.displayName)
                                                Spacer()
                                                Text(String(format: "%.1f s", display.remaining)).monospacedDigit()
                                            }.font(.callout)
                                            ProgressView(value: display.progress)
                                                .accessibilityValue(String(format: "%.0f%%", display.progress * 100))
                                                .tint(DSTheme.accent)
                                                .controlSize(.small)
                                        }
                                    }
                                }
                                if model.practiceActive {
                                    Button(tr("停止练习（A-Stop）"), systemImage: "stop.fill") { model.aStop() }
                                        .buttonStyle(DSActionStyle(color: DSTheme.danger))
                                        .keyboardShortcut(.delete, modifiers: [])
                                } else {
                                    Button(tr("开始练习赛"), systemImage: "play.circle") { model.startPractice() }
                                        .disabled(!model.canStartPractice)
                                        .help(model.canStartPractice ? tr("开始练习赛") : model.practiceStartRefusal)
                                }
                            }
                        }
                        .reportLayoutFrame(.operationPracticePanel)
                        if model.practiceSeasonYear == 2022 {
                            timeoutPanel
                        }
                        maintenancePanel
                            .reportLayoutFrame(.operationMaintenancePanel)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .reportLayoutFrame(.operationRightColumn)
                }
                .fixedSize(horizontal: false, vertical: true)
                matchTimelinePanel
                    .reportLayoutFrame(.operationTimelinePanel)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .confirmationDialog(tr("确认重启机器人控制器？"), isPresented: $confirmReboot, titleVisibility: .visible) {
            Button(tr("重启控制器"), role: .destructive) { model.rebootRoboRIO() }
        } message: {
            Text(tr("机器人将暂时断开连接。请确认当前已失能。"))
        }
        .confirmationDialog(tr("确认重启机器人程序？"), isPresented: $confirmRestart, titleVisibility: .visible) {
            Button(tr("重启程序"), role: .destructive) { model.restartRobotCode() }
        } message: {
            Text(tr("重启会中断当前程序。请先确认机器人已失能。"))
        }
    }

    /// 比赛时间线：整幅横条，从内容区最左缘到最右缘；「应用官方时序」在面板标题行右端。
    private var matchTimelinePanel: some View {
        DSPanel(title: tr("比赛时间线")) {
            PracticeMatchTimeline(model: model)
        }
        .trailingAccessory {
            Button(tr("应用官方时序")) { model.applyPracticeTimingPreset() }
                .buttonStyle(DSActionStyle())
        }
    }

    private var timeoutPanel: some View {
        DSPanel(title: "2022 Timeout") {
            duration("Timeout", model.timeoutActive ? model.timeoutRemaining : model.timeoutDuration)
            if model.timeoutActive {
                ProgressView(value: timeoutProgress)
                    .tint(DSTheme.accent)
                    .controlSize(.small)
                Button(tr("取消 Timeout"), systemImage: "stop.fill") { model.cancelTimeout() }
                    .buttonStyle(DSActionStyle(color: DSTheme.danger))
            } else {
                Button(tr("开始 Timeout"), systemImage: "pause.circle") { model.startTimeout() }
                    .disabled(model.enabled || model.practiceActive || model.estopEngaged || model.aiControlLocked)
            }
        }
    }

    private var maintenancePanel: some View {
        DSPanel(title: tr("机器人维护"), subtitle: tr("重启会中断控制。请先确认机器人已失能。")) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    restartRobotCodeButton
                    rebootControllerButton
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    restartRobotCodeButton
                    rebootControllerButton
                }
            }
        }
    }

    private var restartRobotCodeButton: some View {
        Button(tr("重启机器人程序"), systemImage: "arrow.clockwise") { confirmRestart = true }
            .buttonStyle(DSActionStyle())
            .disabled(!model.commConnected || model.enabled || model.practiceActive || model.aiControlLocked)
    }

    private var rebootControllerButton: some View {
        Button(tr("重启控制器"), systemImage: "power") { confirmReboot = true }
            .buttonStyle(DSActionStyle())
            .disabled(!model.commConnected || model.enabled || model.practiceActive || model.aiControlLocked)
    }

    private var blueAllianceGroup: some View {
        allianceGroup(title: tr("蓝方"), color: DSTheme.allianceBlue, stations: [.blue1, .blue2, .blue3])
    }

    private var redAllianceGroup: some View {
        allianceGroup(title: tr("红方"), color: DSTheme.allianceRed, stations: [.red1, .red2, .red3])
    }

    private func allianceGroup(title: String, color: Color, stations: [AllianceStation]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
            DSSegmentedControl(
                title: title,
                selection: Binding(get: { model.alliance }, set: { model.setAlliance($0) }),
                options: stations.map { DSSelectOption(value: $0, label: stationLabel($0)) },
                selectedColor: { _ in color }
            )
            .disabled(model.enabled || model.practiceActive || model.aiControlLocked)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stationLabel(_ station: AllianceStation) -> String {
        switch station {
        case .red1: tr("红 1")
        case .red2: tr("红 2")
        case .red3: tr("红 3")
        case .blue1: tr("蓝 1")
        case .blue2: tr("蓝 2")
        case .blue3: tr("蓝 3")
        }
    }

    private func modeRow(_ mode: NIMode, title: String, detail: String, symbol: String) -> some View {
        let selected = model.mode == mode
        let hovered = !modeLocked && hoveredMode == mode
        let fill: Color = selected ? DSTheme.accentDim : (hovered ? DSTheme.hover : DSTheme.card)
        let border: Color = focusedMode == mode
            ? DSTheme.focusRing
            : (selected ? DSTheme.accent.opacity(0.5) : DSTheme.line)
        return Button { model.setMode(mode) } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 19)).frame(width: 26)
                    .foregroundStyle(selected ? DSTheme.accent : DSTheme.textSecondary)
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? DSTheme.accent : DSTheme.textSecondary.opacity(0.4))
            }
            .padding(12)
            .background(fill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(border, lineWidth: focusedMode == mode ? 2 : 1))
            .opacity(modeLocked ? 0.55 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedMode, equals: mode)
        .onHover { inside in
            if inside && !modeLocked { hoveredMode = mode } else if hoveredMode == mode { hoveredMode = nil }
        }
        .help(detail)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var opModePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("SystemCore 程序")).font(.callout.weight(.semibold))
            if model.opModes.isEmpty {
                Text(tr("等待机器人提供 OpMode 列表…")).font(.callout).foregroundStyle(DSTheme.textSecondary)
            } else {
                DSSelectControl(title: "OpMode", selection: Binding(get: { model.selectedOpModeHash }, set: { hash in
                    if let op = model.opModes.first(where: { $0.hash == hash }) { model.selectOpMode(op) }
                }), options: [DSSelectOption(value: UInt64(0), label: tr("选择程序"))] + model.opModes.map {
                    DSSelectOption(value: $0.hash, label: "\($0.group) · \($0.name)")
                })
                .frame(maxWidth: 420)
                .disabled(model.enabled || model.practiceActive || model.aiControlLocked)
                Text(tr("所选程序将在使能时发送给机器人。")).font(.caption).foregroundStyle(DSTheme.textSecondary)
            }
        }
    }

    private func duration(_ title: String, _ seconds: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(DSTheme.textSecondary)
            Text(tr("%d 秒", Int(seconds))).font(.system(size: 20, weight: .semibold)).monospacedDigit()
        }
    }

    private var timeoutProgress: Double {
        guard model.timeoutDuration > 0 else { return 0 }
        return min(1, max(0, 1 - model.timeoutRemaining / model.timeoutDuration))
    }
}

extension DSModel.PracticePhase {
    var displayName: String {
        switch self {
        case .idle: return tr("待机")
        case .delayBeforeAuto: return tr("准备自动阶段")
        case .autonomous: return tr("自动阶段")
        case .delayBeforeTeleop: return tr("准备遥控阶段")
        case .teleoperated: return tr("遥控阶段")
        case .transitionShift: return "Transition Shift"
        case .allianceShift1: return "Alliance Shift 1"
        case .allianceShift2: return "Alliance Shift 2"
        case .allianceShift3: return "Alliance Shift 3"
        case .allianceShift4: return "Alliance Shift 4"
        case .endgame: return "Endgame"
        case .finished: return tr("练习已结束")
        }
    }
}
