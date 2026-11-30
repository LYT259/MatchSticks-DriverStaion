import SwiftUI
import DSCore

struct RootView: View {
    let model: DSModel
    let updates: UpdateCenter
    let windowFlow: DriverStationWindowFlow
    @State private var selection: Page
    @State private var simProcess: Process?
    @State private var connectionDraft = ConnectionDraft()
    @Environment(\.openWindow) private var openWindow
    // 语言切换由观察驱动 body 重算，不重建整树，保留页面与控件状态。
    @ObservedObject private var language = LanguageManager.shared
    /// 仅供 UI 基准截图工具：离屏窗口没有真实窗口，跳过标题栏装饰层与窗口流绑定。
    private let chromeAccessoryEnabled: Bool

    /// `initialPage` 仅供 UI 基准截图工具（UiReferenceSnapshots）指定要渲染的页面；生产入口用默认值。
    init(model: DSModel, updates: UpdateCenter, windowFlow: DriverStationWindowFlow, initialPage: Page = .operation, chromeAccessoryEnabled: Bool = true) {
        self.model = model
        self.updates = updates
        self.windowFlow = windowFlow
        self.chromeAccessoryEnabled = chromeAccessoryEnabled
        _selection = State(initialValue: initialPage)
    }

    enum Page: String, CaseIterable, Hashable {
        case operation, setup, usb, mac, robot, camera, messages, permissions, settings
        var title: String {
            switch self {
            case .operation: return tr("驾驶")
            case .setup: return tr("连接")
            case .usb: return tr("手柄")
            case .mac: return tr("Mac")
            case .robot: return tr("机器人")
            case .camera: return tr("摄像头")
            case .messages: return tr("控制台")
            case .permissions: return tr("权限与帮助")
            case .settings: return tr("设置")
            }
        }
        var symbol: String {
            switch self {
            case .operation: return "steeringwheel"
            case .setup: return "network"
            case .usb: return "gamecontroller"
            case .mac: return "desktopcomputer"
            case .robot: return "stethoscope"
            case .camera: return "video"
            case .messages: return "terminal"
            case .permissions: return "questionmark.circle"
            case .settings: return "gearshape"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
                .ignoresSafeArea(.container, edges: .vertical)
            VStack(spacing: 0) {
                HStack(alignment: .center) {
                    Text(selection.title).font(.system(size: 22, weight: .semibold))
                    Spacer()
                }
                .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 16)
                DSStatusBar(model: model,
                            openConnection: { selection = .setup },
                            openJoysticks: { selection = .usb })
                    .padding(.horizontal, 24).padding(.bottom, 16)
                Divider()
                pageContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                SafetyControlBar(model: model)
            }
            .background(DSTheme.canvas)
        }
        .background(DSTheme.canvas)
        .tint(DSTheme.accent)
        .foregroundStyle(DSTheme.textPrimary)
        .font(.system(size: 13))
        .buttonStyle(DSActionStyle())
        .background(alignment: .topLeading) {
            MainWindowDoubleClickHandler()
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
        }
        // 迷你驾驶台入口 / 更新角标 / Star 固定在窗口标题栏右端（见 WindowChromeAccessory）。
        // 不用 .toolbar：其 placement 在当前 macOS 的非全屏窗口里会排到左侧、压住侧栏分隔线。
        .background {
            if chromeAccessoryEnabled {
                WindowChromeAccessory { WindowChromeControls(windowFlow: windowFlow, updates: updates) }
            }
        }
        .onAppear { if chromeAccessoryEnabled { bindWindowFlow() } }
    }

    /// 绑定窗口效果执行器：优先用 WindowIdentity 登记的真实窗口；Mini / 主窗口不存在时经 SwiftUI openWindow 重建。
    private func bindWindowFlow() {
        windowFlow.perform = { effect in
            DriverStationWindowPresenter.apply(effect,
                                               openMini: { openWindow(id: "mini") },
                                               openMain: { openWindow(id: "main") },
                                               knownMini: windowFlow.attachedMiniWindow,
                                               knownMain: windowFlow.attachedMainWindow)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            DriverStationBrandView(model: model)
                .padding(.horizontal, 22).padding(.top, 46).padding(.bottom, 32)
            navGroup(tr("操作"), pages: [.operation, .setup, .usb])
            navGroup(tr("监测"), pages: [.mac, .robot, .camera, .messages])
                .padding(.top, 22)
            Spacer(minLength: 24)
            VStack(alignment: .leading, spacing: 5) {
                navRow(.settings)
                navRow(.permissions)
            }
            Divider().padding(.vertical, 16).padding(.horizontal, 10)
            VStack(alignment: .leading, spacing: 5) {
                Text(model.teamNumber > 0 ? "TEAM \(model.teamNumber)" : tr("尚未设置队伍"))
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                Text(tr("仅供练习与调试")).font(.caption).foregroundStyle(DSTheme.textSecondary)
            }
            .padding(.horizontal, 12).padding(.bottom, 22)
        }
        .padding(.horizontal, 10)
        .frame(width: 196)
        .background(DSTheme.sidebar)
    }

    private func navGroup(_ title: String, pages: [Page]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(DSTheme.textSecondary)
                .padding(.leading, 12).padding(.bottom, 5)
            ForEach(pages, id: \.self) { navRow($0) }
        }
    }

    private func navRow(_ page: Page) -> some View {
        Button { selection = page } label: {
            HStack(spacing: 10) {
                Image(systemName: page.symbol).font(.system(size: 14)).frame(width: 20)
                Text(page.title).font(.system(size: 12, weight: selection == page ? .semibold : .medium))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .foregroundStyle(selection == page ? DSTheme.accentText : DSTheme.textPrimary)
            .background(selection == page ? DSTheme.accentDim : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == page ? .isSelected : [])
    }

    @ViewBuilder private var pageContent: some View {
        switch selection {
        case .operation: OperationView(model: model)
        case .setup: SetupView(model: model, simProcess: $simProcess, draft: connectionDraft)
        case .settings: SettingsView(model: model)
        case .usb: USBDevicesView(model: model)
        case .mac: MacStatusView(model: model)
        case .robot: RobotView(model: model)
        case .camera: CameraView(model: model)
        case .messages: MessagesView(model: model)
        case .permissions: PermissionsView(model: model)
        }
    }
}

// Available from every page; all actions call the existing safety-gated model.
struct SafetyControlBar: View {
    let model: DSModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if model.enabled {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tr("运行时间")).font(.caption).foregroundStyle(DSTheme.textSecondary)
                        Text(String(format: "%02d:%04.1f", Int(model.enabledElapsed) / 60, model.enabledElapsed.truncatingRemainder(dividingBy: 60)))
                            .font(.system(size: 15, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(model.uiStatusColor)
                    }
                    .frame(minWidth: 110, alignment: .leading)
                }
                Spacer(minLength: 8)
                Button { model.setEnabled(true) } label: {
                    controlLabel(tr("使能"), hint: "[ + ] + \\", symbol: "play.fill")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.success, prominent: true))
                .disabled(!model.canEnable || model.remoteEstopReported)
                .help(model.remoteEstopReported ? tr("机器人仍报告急停，使能不可用；等待复位生效或到驾驶页重启机器人程序。") : tr("使能机器人（需已连接且无急停）"))
                // Intentionally no keyboardShortcut: only ShortcutManager's three-key chord enables.
                Button { model.setEnabled(false) } label: {
                    controlLabel(tr("失能"), hint: "Return", symbol: "stop.fill")
                }
                .buttonStyle(DSActionStyle())
                Divider().frame(height: 36).padding(.horizontal, 3)
                Button { model.triggerEstop() } label: {
                    controlLabel(model.estopEngaged ? tr("急停已锁定") : tr("急停"), hint: "Space", symbol: "exclamationmark.octagon.fill")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.danger, prominent: true))
                .disabled(model.estopEngaged)
            }
            if !model.enableExplanation.isEmpty || model.estopEngaged {
                HStack(alignment: .center, spacing: 10) {
                    Text(model.enableExplanation).font(.system(size: 12)).foregroundStyle(DSTheme.textSecondary)
                    if model.estopEngaged {
                        Button(tr("复位急停")) { model.resetEstop() }
                            .help(tr("请求重启机器人程序以解除急停锁存。快捷键：Esc + I。"))
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 16)
        .background(DSTheme.sidebar)
    }

    private func controlLabel(_ title: String, hint: String, symbol: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(hint).font(.system(size: 10, weight: .medium, design: .monospaced))
            }
        }
        .frame(minWidth: 92, minHeight: 34, alignment: .leading)
    }
}
