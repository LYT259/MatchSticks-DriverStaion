import SwiftUI
import DSCore

// Connection edits stay local until Apply; all transport, simulator ownership, and control decisions remain in DSModel.
// The draft object is owned by RootView and survives navigation; untouched drafts follow the model's effective target.
struct SetupView: View {
    @Bindable var model: DSModel
    @Bindable var draft: ConnectionDraft
    @State private var actionMessage = ""

    init(model: DSModel, draft: ConnectionDraft) {
        self.model = model
        self.draft = draft
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                connectionPanel
                simulatorPanel
                Label(tr("仅供练习与测试使用，第三方 Driver Station 不用于正式比赛。"), systemImage: "flag.2.crossed")
                    .font(.footnote)
                    .foregroundStyle(DSTheme.textSecondary)
                    .padding(.horizontal, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(DSTheme.canvas)
        .onAppear {
            // 未编辑的草稿跟随生效目标：AUTO_SIM / 启动或停止模拟器会切换当前目标
            if !draft.userEdited { draft.load(from: model) }
        }
        .onChange(of: model.teamNumber) { _, _ in syncDraftIfClean() }
        .onChange(of: model.manualIP) { _, _ in syncDraftIfClean() }
        .onChange(of: model.manualRadioIP) { _, _ in syncDraftIfClean() }
        .onChange(of: model.protocolKind) { _, _ in syncDraftIfClean() }
        .onChange(of: model.effectiveManualIP) { _, _ in syncDraftIfClean() }
        .onChange(of: model.effectiveProtocolKind) { _, _ in syncDraftIfClean() }
    }

    private func syncDraftIfClean() {
        guard !draft.userEdited else { return }
        draft.load(from: model)
    }

    private var displayedFeedbackMessage: String {
        if !actionMessage.isEmpty { return actionMessage }
        return model.builtInSimulator.statusMessage
    }

    private var connectionPanel: some View {
        DSPanel(title: tr("连接机器人")) {
            HStack(spacing: 10) {
                DSBadge(text: connectionStatus, color: model.commConnected ? DSTheme.success : DSTheme.textSecondary,
                        symbol: model.commConnected ? "checkmark.circle.fill" : "network")
                if model.commConnected {
                    Text(model.connectionDetail)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(DSTheme.textSecondary)
                        .textSelection(.enabled)
                }
                if model.simulatorTargetOverrideActive {
                    DSBadge(text: tr("临时连接本机"), color: DSTheme.accent, symbol: "desktopcomputer")
                }
                Spacer(minLength: 8)
                Button(tr("重新扫描手柄")) { model.rescanJoysticks() }
                    .buttonStyle(DSActionStyle())
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(tr("机器人类型")).font(.system(size: 12, weight: .medium))
                DSSegmentedControl(title: tr("机器人类型"), selection: $draft.protocolKind, options: [
                    DSSelectOption(value: DSClient.ProtocolKind.ni, label: "roboRIO 1.0 / 2.0"),
                    DSSelectOption(value: DSClient.ProtocolKind.mrc, label: tr("SystemCore · 实验性")),
                ])
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(tr("队伍号或 IP 地址")).font(.system(size: 12, weight: .medium))
                TextField(tr("例如 1234 或 10.12.34.2"), text: $draft.targetText)
                    .textFieldStyle(DSTextFieldStyle(font: .system(size: 13, design: .monospaced)))
                    .accessibilityLabel(tr("队伍号或 IP 地址"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 8) {
                Text(tr("Radio IP（可选）")).font(.system(size: 12, weight: .medium))
                TextField(tr("留空自动：10.T.E.1"), text: $draft.radioIPText)
                    .textFieldStyle(DSTextFieldStyle(font: .system(size: 13, design: .monospaced)))
                    .accessibilityLabel(tr("Radio IP（可选）"))
                Text(tr("Cudy TR1200 教程配置时留空 Radio IP：自动探测 10.T.E.1，roboRIO 由 IP/MAC binding 使用 10.T.E.2。"))
                    .font(.system(size: 11))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let validationMessage {
                Label(validationMessage, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12)).foregroundStyle(DSTheme.warningText)
            }

            Divider()
            HStack(spacing: 12) {
                if connectionEditingLocked {
                    Label(tr("先失能并结束练习，再更改连接目标。"), systemImage: "lock.fill")
                        .font(.system(size: 12)).foregroundStyle(DSTheme.textSecondary)
                } else if hasConnectionChanges {
                    Text(tr("尚未应用；修改会保留到应用或还原"))
                        .font(.system(size: 12)).foregroundStyle(DSTheme.textSecondary)
                } else if !displayedFeedbackMessage.isEmpty {
                    Text(displayedFeedbackMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(tr("操作结果：%@", displayedFeedbackMessage))
                }
                Spacer()
                if hasConnectionChanges {
                    Button(tr("还原")) { resetConnectionDraft() }
                        .buttonStyle(DSActionStyle())
                }
                Button(tr("应用连接设置")) { applyConnectionSettings() }
                    .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
                    .disabled(!hasConnectionChanges || validationMessage != nil || connectionEditingLocked)
            }
            if !displayedFeedbackMessage.isEmpty && (connectionEditingLocked || hasConnectionChanges) {
                Text(displayedFeedbackMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(tr("操作结果：%@", displayedFeedbackMessage))
            }
        }
    }

    private var simulatorPanel: some View {
        DSPanel(title: tr("没有机器人？先试用模拟器")) {
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(DSTheme.textSecondary)
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.simulatorRunning ? tr("本机模拟器正在运行") : tr("试用连接、控制和状态反馈"))
                        .font(.callout.weight(.medium))
                    if let subtitle = simulatorPanelSubtitle {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(DSTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                if model.simulatorRunning {
                    Button(tr("停止模拟器")) { stopSim() }
                        .buttonStyle(DSActionStyle())
                        .disabled(connectionEditingLocked)
                } else {
                    Button(tr("启动模拟器")) { launchSim() }
                        .buttonStyle(DSActionStyle())
                        .disabled(connectionEditingLocked)
                }
            }
        }
    }

    private var simulatorPanelSubtitle: String? {
        guard model.simulatorRunning else { return nil }
        if model.simulatorTargetOverrideActive {
            return tr("已临时切换为本机 127.0.0.1，停止后恢复原连接设置。")
        }
        return tr("当前使用你配置的连接目标，停止模拟器不会修改设置。")
    }

    private var connectionStatus: String {
        switch model.commState {
        case .connected: return tr("已连接")
        case .searching: return tr("正在寻找机器人")
        case .idle: return tr("尚未连接")
        }
    }

    private var connectionEditingLocked: Bool { model.uiConnectionEditingLocked }
    private var hasConnectionChanges: Bool { draft.hasChanges(comparedTo: model) }

    private var validationMessage: String? {
        if draft.parsedTarget == nil {
            return tr("请输入非负队伍号或有效的 IPv4 地址；队伍号 0 表示仅 USB。")
        }
        if draft.parsedRadioTarget == nil {
            return tr("请输入有效的 Radio IPv4 地址，或留空使用队号自动探测。")
        }
        return nil
    }

    private func resetConnectionDraft() {
        draft.load(from: model)
        actionMessage = ""
        model.builtInSimulator.clearStatusMessage()
    }

    private func applyConnectionSettings() {
        guard !connectionEditingLocked else { return }
        guard draft.apply(to: model) else { return }
        resetConnectionDraft()
        actionMessage = tr("已应用连接设置，正在寻找机器人。")
    }

    private func launchSim() {
        guard !connectionEditingLocked else { return }
        actionMessage = ""
        if case .started = model.startBuiltInSimulator() {
            draft.load(from: model)
        }
    }

    private func stopSim() {
        guard !connectionEditingLocked else { return }
        actionMessage = ""
        _ = model.stopBuiltInSimulator()
        syncDraftIfClean()
    }
}
