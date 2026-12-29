import SwiftUI
import DSCore

struct MiniView: View {
    let model: DSModel
    let flow: DriverStationWindowFlow
    /// 更新中心与自动化测试实例状态：带验收钩子的实例被重新打开时，Mini 上也给同样的提示（#619）。
    var updates: UpdateCenter? = nil
    var acceptance: AcceptanceInstanceContext? = nil
    @State private var refresh = RobotRefreshFlow()
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MiniConsoleBar(model: model, flow: flow, refresh: refresh)
            .onAppear {
                refresh.bindAction { model.refreshRobotConnection() }
                flow.perform = { effect in
                    DriverStationWindowPresenter.apply(effect,
                                                       openMini: { openWindow(id: "mini") },
                                                       openMain: { openWindow(id: "main") },
                                                       knownMini: flow.attachedMiniWindow,
                                                       knownMain: flow.attachedMainWindow)
                }
                flow.send(.miniWindowAppeared)
            }
            .overlay(alignment: .top) {
                if let acceptance, let updates {
                    AcceptanceReopenPromptOverlay(model: model, updates: updates, context: acceptance)
                }
            }
    }
}

struct MiniConsoleBar: View {
    let model: DSModel
    let flow: DriverStationWindowFlow
    let refresh: RobotRefreshFlow

    var body: some View {
        Group {
            switch model.miniReferenceStyle {
            case .niClassic:
                MiniNIClassicView(model: model, flow: flow,
                                  openPermissions: { flow.send(.permissionsRequested) })
            case .firstModern:
                FIRSTDriverStationView(model: model, flow: flow, refresh: refresh)
            }
        }
        .frame(minWidth: 768, minHeight: 128, alignment: .leading)
        .background(DSTheme.canvas)
        .tint(DSTheme.accent)
        .foregroundStyle(DSTheme.textPrimary)
        .buttonStyle(DSActionStyle())
        .onChange(of: model.commState) { _, _ in
            refresh.noteCommStateChange()
        }
        .task(id: refresh.generation) {
            guard refresh.isRefreshing else { return }
            try? await Task.sleep(for: .seconds(RobotRefreshFlow.maxSpinInterval))
            refresh.settle()
        }
    }
}

/// Mini 窗口标题栏里的刷新键：重新搜索机器人。已连接时不可用。
struct MiniRefreshButton: View {
    let model: DSModel

    var body: some View {
        Button { model.refreshRobotConnection() } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 22, height: 22)
                .background(DSTheme.button, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DSTheme.line))
                .foregroundStyle(DSTheme.textPrimary)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(model.commConnected)
        .help(tr("刷新机器人连接"))
        .accessibilityLabel(tr("刷新机器人连接"))
    }
}

/// Mini 窗口标题栏里的急停入口。
///
/// 两套官方界面（FRC Driver Station / FIRST Driver Station）都没有鼠标急停键，急停只走空格；
/// 这里是空格之外的鼠标备用入口。急停锁存后急停键本身变成不可点，复位是旁边另一个位置的
/// 「复位急停」键——急停键不会被第二次点击解除。没锁存时复位键的位置留空，标题栏的总宽不变
/// （标题栏附属视图的宽度只在挂上时量一次）。
struct MiniEStopControl: View {
    @Bindable var model: DSModel

    static let resetWidth: CGFloat = 100
    static let resetGap: CGFloat = 8

    var body: some View {
        HStack(spacing: Self.resetGap) {
            Button { model.triggerEstop(source: .uiButton) } label: {
                Label(tr("急停"), systemImage: "exclamationmark.octagon.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(DSTheme.danger, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .foregroundStyle(.white)
                    // .plain 样式不会自动压暗，锁存后自己压暗，看出它已经不可点。
                    .opacity(model.estopEngaged ? 0.4 : 1)
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(model.estopEngaged)
            .help(model.estopEngaged ? tr("急停已锁定；请使用旁边的「复位急停」。") : tr("急停") + " (Space)")
            .accessibilityLabel(tr("急停"))
            ZStack {
                Color.clear.frame(width: Self.resetWidth, height: 1)
                if model.estopEngaged {
                    Button { model.resetEstop() } label: {
                        Text(tr("复位急停"))
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .padding(.horizontal, 8)
                            .frame(width: Self.resetWidth, height: 22)
                            .background(DSTheme.button, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DSTheme.line))
                            .foregroundStyle(DSTheme.textPrimary)
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(tr("先请求重启机器人程序；若急停锁存未解除，请在 roboRIO 上重启控制器（Reboot）。快捷键：Esc + I。"))
                    .accessibilityLabel(tr("复位急停"))
                }
            }
            .frame(width: Self.resetWidth, height: 22)
        }
    }
}

struct MiniEnableGateNotice: View {
    let model: DSModel
    var explanation: String? = nil
    var openPermissions: () -> Void = {}

    var body: some View {
        let text = explanation ?? model.enableExplanation
        if !text.isEmpty && (explanation != nil || !model.enabled) {
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .font(.system(size: 10))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300, alignment: .leading)
                if !model.stopGateAllowsEnable {
                    Button(tr("权限与帮助"), action: openPermissions)
                        .font(.system(size: 10, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(DSTheme.accentText)
                }
            }
            .frame(maxWidth: 300, alignment: .leading)
            .accessibilityElement(children: .contain)
        }
    }
}

// MARK: - Mini 窗口标题栏右端的窗口级操作区
//
// 急停 / 复位急停、刷新机器人连接、「界面样式」切换（FRC Driver Station / FIRST Driver Station）
// 和「返回完整驾驶台」放在 Mini 窗口标题栏的右端（WindowChromeAccessory）。标题栏是系统区域，不占官方界面的内容区，
// 两套界面下位置相同，不会和任何官方控件重叠。控件高度压到标题栏的 28pt 以内。

struct MiniChromeControls: View {
    @Bindable var model: DSModel
    let windowFlow: DriverStationWindowFlow

    var body: some View {
        HStack(spacing: 8) {
            MiniEStopControl(model: model)
            MiniRefreshButton(model: model)

            Picker(tr("Mini UI 参考"), selection: $model.miniReferenceStyle) {
                ForEach(MiniReferenceStyle.allCases, id: \.self) { style in
                    Text(style.displayName).tag(style)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 196)
            .accessibilityLabel(tr("Mini UI 参考"))

            Button { windowFlow.send(.returnToMainTapped) } label: {
                Label(tr("返回完整驾驶台"), systemImage: "arrow.up.left.and.arrow.down.right")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(DSTheme.button, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DSTheme.line))
                    .foregroundStyle(DSTheme.textPrimary)
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(tr("隐藏迷你驾驶台并恢复完整主窗口。"))
            .accessibilityLabel(tr("返回完整驾驶台"))
        }
        .padding(.leading, 12)
    }
}
