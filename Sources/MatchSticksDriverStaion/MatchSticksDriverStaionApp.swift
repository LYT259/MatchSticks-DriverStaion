import SwiftUI
import DSCore

// UI 干测试 bundle 有自己的 @main（main.swift）：编译时经 -DMATCHSTICKS_DS_UI_TEST_BUNDLE
// 去掉这里的入口，RootView 才能被 UiReferenceSnapshots 直接使用。
#if !MATCHSTICKS_DS_UI_TEST_BUNDLE
@main
#endif
struct MatchSticksDriverStaionApp: App {
    @State private var model = DSModel()
    @State private var updates = UpdateCenter()
    @State private var windowFlow = DriverStationWindowFlow()
    /// 带验收钩子启动时（AI 会话 / E2E）在窗口上标明，并在人重新打开时给出回到正常模式的出路（#619）。
    @State private var acceptance = AcceptanceInstanceContext()
    // SwiftUI 在 App.run() 阶段会安装自己的 NSApplication.delegate；在 init() 里直接赋值会被覆盖，
    // applicationShouldTerminateAfterLastWindowClosed 永远不会被调用（2026-11-29 真机验收发现）。
    // 官方做法是 NSApplicationDelegateAdaptor：SwiftUI 会把代理方法转发给它。
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate

    init() {
        if !Bundle.main.bundlePath.hasSuffix(".app") {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        // Mini 的 FIRST Driver Station 界面用随包的 Roboto / Roboto Mono；只对显式引用它们的视图生效。
        AppFonts.registerBundled()
    }

    var body: some Scene {
        Window("MatchSticks Driver Station", id: "main") {
            RootView(model: model, updates: updates, windowFlow: windowFlow, acceptance: acceptance)
                .frame(minWidth: 1040, minHeight: 740)
                .task {
                    // 只有带验收钩子的实例才接管「重新打开」；没带钩子时处理器为 nil，SwiftUI 走默认分支（#619）。
                    appDelegate.reopenHandler = acceptance.hooks.isActive
                        ? { hasVisibleWindows in
                            acceptance.noteReopen(hasVisibleWindows: hasVisibleWindows)
                            // 接管之后 SwiftUI 不再还原窗口：没有可见窗口时把主窗口带回屏幕。
                            if !hasVisibleWindows { windowFlow.restoreVisibleWindowForReopen() }
                        }
                        : nil
                    model.shortcuts.install()
                    model.start()
                    updates.attach(model: model)
                    updates.start()
                }
                .background(WindowIdentity(identifier: DriverStationWindowPresenter.mainWindowIdentifier,
                                           onAttach: { windowFlow.noteMainWindowAttached($0) }))
                .background(MiniWindowCloseObserver { model.handleMainWindowWillClose() })
                .background(WindowScreenConfigurator())
        }
        .defaultSize(width: 1180, height: 820)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        // 标准标题栏：原生 standardWindowButton（红绿灯/缩放）位置与行为，
        // 内容不自绘标题栏背景；宽横向驾驶台见 MiniConsoleBar。
        Window("Mini Driver Station", id: "mini") {
            MiniView(model: model, flow: windowFlow, updates: updates, acceptance: acceptance)
                .frame(minWidth: 768, minHeight: MiniFloatingWindow.contentHeight)
                .background(MiniFloatingWindowConfigurator())
                .background(WindowIdentity(identifier: DriverStationWindowPresenter.miniWindowIdentifier,
                                           onAttach: { windowFlow.noteMiniWindowAttached($0) }))
                // 标题栏右端：带验收钩子时先挂常驻标识（紧凑形式，标题栏放不下完整文案），再是界面样式切换 + 返回完整驾驶台。
                // 都不占两套官方界面的内容区。
                .background(WindowChromeAccessory {
                    if acceptance.showsBadge {
                        HStack(spacing: 8) {
                            AcceptanceInstanceBadge(hooks: acceptance.hooks, compact: true)
                            MiniChromeControls(model: model, windowFlow: windowFlow)
                        }
                    } else {
                        MiniChromeControls(model: model, windowFlow: windowFlow)
                    }
                })
                .background(MiniWindowCloseObserver { windowFlow.send(.miniWindowClosed) })
        }
        .defaultSize(width: 1280, height: MiniFloatingWindow.contentHeight)
        .windowResizability(.contentMinSize)
    }
}

/// 连接草稿（RootView 常驻，跨页面导航保留）：应用前的一切编辑都留在这里，
/// 避免「切到别的页再回来，草稿被清空」。userEdited 标记未动过的草稿，
/// 进页时自动跟随模型（MATCHSTICKS_DRIVER_STAION_AUTO_SIM / 启动模拟器会改写连接目标）。
struct RootView: View {
    let model: DSModel
    let updates: UpdateCenter
    let windowFlow: DriverStationWindowFlow
    /// 应用级的自动化测试实例状态；nil = 没有带验收钩子（测试与离屏基准截图的默认值）。
    let acceptance: AcceptanceInstanceContext?

    @State private var room: PracticeRoomState
    @State private var selection: Page = .operation
    @State private var hoveredPage: Page?
    @FocusState private var focusedPage: Page?

    /// 仅供 UI 基准截图工具（UiReferenceSnapshots）及测试指定初始页面与房间状态；生产入口用默认值。
    init(model: DSModel, updates: UpdateCenter, windowFlow: DriverStationWindowFlow, initialPage: Page = .operation,
         acceptance: AcceptanceInstanceContext? = nil, room: PracticeRoomState? = nil) {
        self.model = model
        self.updates = updates
        self.windowFlow = windowFlow
        self.acceptance = acceptance
        _room = State(initialValue: room ?? PracticeRoomState())
        _selection = State(initialValue: initialPage)
    }

    @State private var connectionDraft = ConnectionDraft()
    @Environment(\.openWindow) private var openWindow
    // 语言切换由观察驱动 body 重算，不重建整树，保留页面与控件状态。
    @ObservedObject private var language = LanguageManager.shared

    enum Page: String, CaseIterable, Hashable {
        case operation, room, ai, setup, usb, mac, robot, camera, messages, permissions, settings
        var title: String {
            switch self {
            case .room: return tr("联机练习赛")
            case .ai: return tr("AI 控制与权限")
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
            case .room: return "person.3"
            case .ai: return "cpu"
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
                HStack(alignment: .center, spacing: 12) {
                    Text(selection.title)
                        .font(.system(size: 22, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .reportLayoutFrame(.headerTitle)
                    Spacer(minLength: 12)
                    // 带验收钩子的实例：标题行常驻标识，每个页面都在（#619）。
                    if let acceptance, acceptance.showsBadge {
                        AcceptanceInstanceBadge(hooks: acceptance.hooks)
                    }
                    if ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"] != "1" {
                        WindowChromeControls(windowFlow: windowFlow, updates: updates)
                            .reportLayoutFrame(.windowChromeControls)
                    }
                }
                .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 16)
                DSStatusBar(model: model,
                            openConnection: { selection = .setup },
                            openJoysticks: { selection = .usb },
                            openAI: { selection = .ai })
                    .reportLayoutFrame(.statusBar)
                    .padding(.horizontal, 24).padding(.bottom, 16)
                Divider()
                pageContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                SafetyControlBar(model: model, openPermissions: { windowFlow.send(.permissionsRequested) },
                                 isOnPermissionsPage: selection == .permissions)
                    .reportLayoutFrame(.safetyBar)
            }
            .background(DSTheme.canvas)
            .reportLayoutFrame(.mainColumnBounds)
            .coordinateSpace(name: DesktopLayoutGeometry.coordinateSpaceName)
            // 人重新打开带钩子的实例时的提示：浮在内容列顶部居中，只拦自身区域（#619）。
            .overlay(alignment: .top) {
                if let acceptance {
                    AcceptanceReopenPromptOverlay(model: model, updates: updates, context: acceptance)
                }
            }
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
        .onAppear {
            bindWindowFlow()
            presentPermissionsRequest()
            room.onSafetyDisable = { [model] in
                model.setEnabled(false)
            }
            room.syncLocalObservation(from: model)
        }
        .onDisappear {
            room.shutdown()
        }
        .onChange(of: model.commState) { _, _ in
            room.syncLocalObservation(from: model)
        }
        .onChange(of: model.teamNumber) { _, _ in
            room.syncLocalObservation(from: model)
        }
        .onChange(of: model.estopEngaged) { _, _ in
            room.syncLocalObservation(from: model)
        }
        .onChange(of: model.canEnable) { _, _ in
            room.syncLocalObservation(from: model)
        }
        .onChange(of: windowFlow.permissionsRequestPending) { _, _ in
            presentPermissionsRequest()
        }
    }

    private func presentPermissionsRequest() {
        if windowFlow.consumePermissionsRequest() { selection = .permissions }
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

    // 侧栏垂直间距与 Tauri 端（app/web/src/styles/ui.css）对齐：11 个导航项（含英文 3 项折行）
    // 在 1040×740 最小窗口下无需滚动即可完整展示；同时保留导航区纵向滚动和底部固定说明，
    // 防止更小高度或字号缩放时「仅供练习与调试 / Practice & debugging only」被裁切。
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        DriverStationBrandView(model: model, isMultiplayerMode: room.isInRoom)
                            .reportSidebarFrame(.brand)
                            .padding(.horizontal, 22).padding(.top, 28).padding(.bottom, 14)
                        navGroup(tr("操作"), pages: [.operation, .setup, .usb])
                        navGroup(tr("监测"), pages: [.mac, .robot, .camera, .messages])
                            .padding(.top, 10)
                        navGroup(tr("扩展"), pages: [.room, .ai])
                            .padding(.top, 10)
                        Spacer(minLength: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            navRow(.settings)
                            navRow(.permissions)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                }
                .scrollIndicators(.automatic)
                .scrollBounceBehavior(.basedOnSize)
                .reportSidebarFrame(.scrollViewport)
            }
            Divider().padding(.vertical, 10).padding(.horizontal, 20)
            sidebarFooter
                .padding(.horizontal, 10)
        }
        .frame(width: 196)
        .background(DSTheme.sidebar)
        .reportSidebarFrame(.sidebarBounds)
        .coordinateSpace(name: RootSidebarGeometry.coordinateSpaceName)
    }

    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.teamNumber > 0 ? "TEAM \(model.teamNumber)" : tr("尚未设置队伍"))
                .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("sidebar-team-status")
                .reportSidebarFrame(.teamStatus)
            Text(tr("仅供练习与调试"))
                .font(.caption)
                .foregroundStyle(DSTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("sidebar-practice-notice")
                .reportSidebarFrame(.practiceNotice)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.bottom, 14)
        .layoutPriority(1)
    }

    private func navGroup(_ title: String, pages: [Page]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(DSTheme.textSecondary)
                .padding(.leading, 12).padding(.bottom, 3)
                .reportSidebarFrame(.groupTitle(title))
            ForEach(pages, id: \.self) { navRow($0) }
        }
    }

    private func navRow(_ page: Page) -> some View {
        let isSelected = selection == page
        let isHovered = hoveredPage == page
        return Button { selection = page } label: {
            HStack(spacing: 10) {
                Image(systemName: page.symbol).font(.system(size: 14)).frame(width: 20)
                Text(page.title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if page == .ai {
                    let badge = model.aiBadge
                    if badge.pendingCount > 0 {
                        Text("\(badge.pendingCount)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(DSTheme.warning, in: Capsule())
                    } else if model.aiState.configuredLevel != .off || model.aiState.listening {
                        Circle()
                            .fill(badge.tone.color)
                            .frame(width: 7, height: 7)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .foregroundStyle(isSelected ? DSTheme.accentText : DSTheme.textPrimary)
            .background(isSelected ? DSTheme.accentDim : (isHovered ? DSTheme.hover.opacity(0.65) : .clear),
                        in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7)
                .strokeBorder(focusedPage == page ? DSTheme.focusRing : .clear, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedPage, equals: page)
        .onHover { inside in
            if inside { hoveredPage = page } else if hoveredPage == page { hoveredPage = nil }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("sidebar-nav-\(page.rawValue)")
        .reportSidebarFrame(.nav(page))
    }

    @ViewBuilder private var pageContent: some View {
        switch selection {
        case .room: PracticeRoomView(room: room)
        case .ai: AIControlView(model: model, openPermissions: { windowFlow.send(.permissionsRequested) })
        case .operation: OperationView(model: model, openPermissions: { windowFlow.send(.permissionsRequested) })
        case .setup: SetupView(model: model, draft: connectionDraft)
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
    var openPermissions: () -> Void = {}
    var isOnPermissionsPage: Bool = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if model.enabled {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tr("运行时间")).font(.caption).foregroundStyle(DSTheme.textSecondary)
                        Text(String(format: "%02d:%04.1f", Int(model.enabledElapsed) / 60, model.enabledElapsed.truncatingRemainder(dividingBy: 60)))
                            .font(.system(size: 15, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(DSTheme.accessibleForeground(for: model.uiStatusColor))
                    }
                    .frame(minWidth: 110, alignment: .leading)
                }
                Spacer(minLength: 8)
                Button { model.setEnabled(true) } label: {
                    controlLabel(tr("使能"), hint: "[ + ] + \\", symbol: "play.fill")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.success, prominent: true))
                .disabled(!model.canEnable || model.remoteEstopReported)
                .help(model.enableActionExplanation)
                // Intentionally no keyboardShortcut: only ShortcutManager's three-key chord enables.
                Button { model.setEnabled(false) } label: {
                    controlLabel(tr("失能"), hint: "Return", symbol: "stop.fill")
                }
                .buttonStyle(DSActionStyle())
                Divider().frame(height: 36).padding(.horizontal, 3)
                Button { model.triggerEstop(source: .uiButton) } label: {
                    controlLabel(model.estopEngaged ? tr("急停已锁定") : tr("急停"), hint: "Space", symbol: "exclamationmark.octagon.fill")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.danger, prominent: true))
                .disabled(model.estopEngaged)
            }
            if !model.enableExplanation.isEmpty || model.estopEngaged {
                HStack(alignment: .top, spacing: 10) {
                    Text(model.enableExplanation)
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.isGlobalStopGatePrimaryBlocker && !isOnPermissionsPage {
                        Button(tr("权限与帮助"), action: openPermissions)
                    }
                    if model.estopEngaged {
                        Button(tr("复位急停")) { model.resetEstop() }
                            .help(tr("先请求重启机器人程序；若急停锁存未解除，请在 roboRIO 上重启控制器（Reboot）。快捷键：Esc + I。"))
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

/// 侧栏关键元素在 `RootSidebarGeometry.coordinateSpaceName` 内的真实 SwiftUI 布局框，
/// 供原生布局回归核对最小窗口、动态缩放与底部安全说明不被裁切；生产路径无额外开销。
enum RootSidebarElement: Hashable, Sendable {
    case sidebarBounds
    case scrollViewport
    case brand
    case groupTitle(String)
    case nav(RootView.Page)
    case teamStatus
    case practiceNotice
}

struct RootSidebarGeometry: Equatable {
    static let coordinateSpaceName = "matchsticks.rootSidebar"
    var frames: [RootSidebarElement: CGRect] = [:]
}

struct RootSidebarGeometryKey: PreferenceKey {
    static let defaultValue = RootSidebarGeometry()
    static func reduce(value: inout RootSidebarGeometry, nextValue: () -> RootSidebarGeometry) {
        value.frames.merge(nextValue().frames) { _, newer in newer }
    }
}

private extension View {
    func reportSidebarFrame(_ element: RootSidebarElement) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: RootSidebarGeometryKey.self,
                    value: RootSidebarGeometry(frames: [element: proxy.frame(in: .named(RootSidebarGeometry.coordinateSpaceName))])
                )
            }
        )
    }
}

/// 主内容区与驾驶页布局几何上报（用于 §0.1 右上角留白、驾驶页双栏对齐与时间线跨栏回归测试）。
enum DesktopLayoutElement: Hashable, Sendable {
    case mainColumnBounds
    case headerTitle
    case windowChromeControls
    case statusBar
    case safetyBar
    case operationLeftColumn
    case operationRightColumn
    case operationPracticePanel
    case operationMaintenancePanel
    case operationTimelinePanel
}

struct DesktopLayoutGeometry: Equatable {
    static let coordinateSpaceName = "matchsticks.desktopLayout"
    var frames: [DesktopLayoutElement: CGRect] = [:]
}

struct DesktopLayoutGeometryKey: PreferenceKey {
    static let defaultValue = DesktopLayoutGeometry()
    static func reduce(value: inout DesktopLayoutGeometry, nextValue: () -> DesktopLayoutGeometry) {
        value.frames.merge(nextValue().frames) { _, newer in newer }
    }
}

extension View {
    func reportLayoutFrame(_ element: DesktopLayoutElement) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: DesktopLayoutGeometryKey.self,
                    value: DesktopLayoutGeometry(frames: [element: proxy.frame(in: .named(DesktopLayoutGeometry.coordinateSpaceName))])
                )
            }
        )
    }
}
