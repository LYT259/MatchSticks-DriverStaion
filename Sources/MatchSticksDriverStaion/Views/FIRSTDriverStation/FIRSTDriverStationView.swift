import SwiftUI
import DSCore

/// Mini Driver Station 的 FIRST Driver Station 界面：左面板（图标栏 + 页面）、中间状态列、右面板（页面 + 图标栏）。
///
/// 结构照官方 2027.0.0-alpha-8：窗口内容区 1280×200，左面板 440、中间 400、右面板 440。
/// 左栏四页是 OpModes / Gamepads / Settings / Reporting，右栏四页是 Graph / Logs / Display and Alerts / Camera；
/// 中间状态列不随页面选择变化。窗口比 1280 宽时多出来的宽度全给右面板的页面。
struct FIRSTDriverStationView: View {
    @Bindable var model: DSModel
    let flow: DriverStationWindowFlow
    let refresh: RobotRefreshFlow
    @State private var leftPage: LeftPage = .opModes
    @State private var rightPage: RightPage = .graph
    @State private var leftCollapsed = false
    @State private var opModeChoice = FIRSTDSOpModeChoice()

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    enum LeftPage: CaseIterable, Hashable {
        case opModes, gamepads, settings, reporting

        var icon: FIRSTDSIcon {
            switch self {
            case .opModes: return .opModes
            case .gamepads: return .gamepad
            case .settings: return .settings
            case .reporting: return .reporting
            }
        }

        var title: String {
            switch self {
            case .opModes: return "OpModes"
            case .gamepads: return "Gamepads"
            case .settings: return "Settings"
            case .reporting: return "Reporting"
            }
        }
    }

    enum RightPage: CaseIterable, Hashable {
        case graph, logs, displayAlerts, camera

        var icon: FIRSTDSIcon {
            switch self {
            case .graph: return .graph
            case .logs: return .logs
            case .displayAlerts: return .displayAlerts
            case .camera: return .camera
            }
        }

        var title: String {
            switch self {
            case .graph: return "Graph"
            case .logs: return "Logs"
            case .displayAlerts: return "Display and Alerts"
            case .camera: return "Camera"
            }
        }
    }

    /// 整页不缩放时需要的宽度。窗口比它窄时（只会发生在测试或极小的屏上）整页等比缩小，
    /// 所有控件都还在、都还能点。
    static let requiredWidth: CGFloat = FIRSTDS.Layout.width

    var body: some View {
        GeometryReader { geo in
            let scale = min(1, geo.size.width / Self.requiredWidth)
            content
                .frame(width: max(geo.size.width, Self.requiredWidth), height: geo.size.height, alignment: .topLeading)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .background(FIRSTDS.background)
        // 这套界面只有深色：系统外观是浅色时，文本框、滚动条这类系统控件也按深色画，
        // 否则浅色外观下的纯文本框会露出白底。
        .environment(\.colorScheme, .dark)
    }

    private var content: some View {
        HStack(spacing: 0) {
            primaryPanel
            FIRSTDSMainPage(model: model, onModeChosen: selectOpMode(for:))
                .frame(width: L.centerWidth, height: L.height)
            secondaryPanel
        }
        .frame(height: L.height, alignment: .topLeading)
        .background(FIRSTDS.background)
        .onChange(of: model.opModes) { _, _ in syncOpModeChoice() }
        .onChange(of: model.selectedOpModeHash) { _, _ in adoptModelOpMode() }
    }

    // MARK: 左面板

    private var primaryPanel: some View {
        ZStack(alignment: .topLeading) {
            rail(LeftPage.allCases, selected: leftPage, indicatorAtTrailing: true) { leftPage = $0 }
                .firstDSFrame(CGRect(x: 0, y: 0, width: L.railWidth, height: L.height))
            if leftCollapsed {
                FIRSTDSSquareButton(icon: .expand, size: L.collapseSize,
                                    fill: FIRSTDS.control, help: "Expand tab page") {
                    withAnimation(.easeInOut(duration: 0.15)) { leftCollapsed = false }
                }
                .firstDSFrame(CGRect(origin: CGPoint(x: L.pagesX, y: L.pagesY), size: L.collapseSize))
            } else {
                leftPageView
                    .firstDSFrame(CGRect(x: L.pagesX, y: L.pagesY, width: L.pagesWidth, height: L.pagesHeight))
            }
        }
        .frame(width: leftCollapsed ? L.collapsedPrimaryWidth : L.primaryWidth, height: L.height, alignment: .topLeading)
    }

    @ViewBuilder private var leftPageView: some View {
        switch leftPage {
        case .opModes:
            FIRSTDSOpModesPage(model: model, choice: $opModeChoice, collapse: { withAnimation(.easeInOut(duration: 0.15)) { leftCollapsed = true } })
        case .gamepads:
            FIRSTDSGamepadPage(model: model)
        case .settings:
            FIRSTDSSettingsPage(model: model)
        case .reporting:
            FIRSTDSReportingPage(model: model, refresh: refresh)
        }
    }

    // MARK: 右面板

    private var secondaryPanel: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                rightPageView
                if showsGateNotice {
                    FIRSTDSEnableGateNotice(model: model, openPermissions: { flow.send(.permissionsRequested) })
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // 页面离面板左缘 5pt（内容区 845），右边也留 5pt 给图标栏。
            .padding(.horizontal, L.secondaryPageInset)
            .padding(.vertical, L.pagesY)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // 图标栏自带固定尺寸；不能再套 firstDSFrame——它的 position 会让图标栏变成可伸缩的，和页面区平分宽度。
            rail(RightPage.allCases, selected: rightPage, indicatorAtTrailing: false) { rightPage = $0 }
        }
        .frame(minWidth: L.secondaryWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 没连接机器人时拒绝原因已经写在状态卡里；急停锁存、界面心跳异常、全局停机键不可用或 AI 控制锁定时，
    /// 在右页上方盖一条说明，把完整原因和「权限与帮助」入口摆出来。
    private var showsGateNotice: Bool {
        !model.enabled && !model.enableExplanation.isEmpty
            && (model.commConnected || model.estopEngaged || !model.stopGateAllowsEnable || !model.watchdogHealthy || model.aiControlLocked)
    }

    @ViewBuilder private var rightPageView: some View {
        switch rightPage {
        case .graph:
            GeometryReader { geo in
                FIRSTDSChart(battery: model.commConnected ? model.batteryHistory : [],
                             lostPackets: model.commConnected ? model.lossHistory.map(\.loss) : [],
                             cpu: model.macCPUHistory.map(\.systemPercent),
                             width: max(L.pagesWidth, geo.size.width))
            }
        case .logs:
            FIRSTDSConsolePage(model: model)
        case .displayAlerts:
            FIRSTDSDisplayAlertsPage(model: model)
        case .camera:
            FIRSTDSCameraPage(model: model)
        }
    }

    // MARK: 图标栏

    private func rail<P: Hashable>(_ pages: [P], selected: P, indicatorAtTrailing: Bool,
                                   select: @escaping (P) -> Void) -> some View {
        VStack(spacing: L.railGap) {
            ForEach(Array(pages.enumerated()), id: \.offset) { _, item in
                railTile(item, isSelected: item == selected, indicatorAtTrailing: indicatorAtTrailing, select: select)
            }
        }
        .padding(.top, L.railTop)
        .frame(width: L.railWidth, height: L.height, alignment: .top)
    }

    private func railTile<P: Hashable>(_ item: P, isSelected: Bool, indicatorAtTrailing: Bool,
                                       select: @escaping (P) -> Void) -> some View {
        let icon: FIRSTDSIcon
        let title: String
        switch item {
        case let page as LeftPage: icon = page.icon; title = page.title
        case let page as RightPage: icon = page.icon; title = page.title
        default: icon = .graph; title = ""
        }
        return Button { select(item) } label: {
            ZStack(alignment: indicatorAtTrailing ? .trailing : .leading) {
                FIRSTDSIconView(icon: icon, size: L.railIconSize, tint: isSelected ? FIRSTDS.accent : FIRSTDS.text)
                    .firstDSSize(CGSize(width: L.railWidth, height: L.railTileHeight))
                if isSelected {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(FIRSTDS.accent)
                        .frame(width: L.railIndicatorWidth, height: L.railIndicatorHeight)
                }
            }
            .firstDSSize(CGSize(width: L.railWidth, height: L.railTileHeight))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: OpMode 选择

    private func syncOpModeChoice() {
        adoptModelOpMode()
        opModeChoice.fillDefaults(from: model.opModes)
    }

    /// 模型里当前携带的 OpMode 归到对应的一组（首次打开或模型被别处改动时）。
    private func adoptModelOpMode() {
        if let current = model.opModes.first(where: { $0.hash == model.selectedOpModeHash }) {
            opModeChoice.adopt(current)
        }
    }

    /// 点了 Tele / Auto / Util：把那一组选中的 OpMode 交给模型。
    private func selectOpMode(for mode: NIMode) {
        if let choice = opModeChoice.option(for: mode) { model.selectOpMode(choice) }
    }
}

/// 三组 OpMode 各自记住的选择（我们的模型一次只携带一个 OpMode，切到哪一组就把哪一组的选择交给它）。
struct FIRSTDSOpModeChoice: Equatable {
    var tele: MRCOpModeInfo?
    var auto: MRCOpModeInfo?
    var util: MRCOpModeInfo?

    static func matches(_ op: MRCOpModeInfo, mode: NIMode) -> Bool {
        let group = op.group.lowercased()
        switch mode {
        case .autonomous: return group.contains("auto")
        case .teleoperated: return group.contains("tele")
        case .test: return !group.contains("auto") && !group.contains("tele")
        }
    }

    func options(_ all: [MRCOpModeInfo], for mode: NIMode) -> [MRCOpModeInfo] {
        all.filter { Self.matches($0, mode: mode) }
    }

    func option(for mode: NIMode) -> MRCOpModeInfo? {
        switch mode {
        case .teleoperated: return tele
        case .autonomous: return auto
        case .test: return util
        }
    }

    mutating func set(_ op: MRCOpModeInfo?, for mode: NIMode) {
        switch mode {
        case .teleoperated: tele = op
        case .autonomous: auto = op
        case .test: util = op
        }
    }

    /// 认领：把这个 OpMode 记到它所属的那一组。
    mutating func adopt(_ op: MRCOpModeInfo) {
        for mode in [NIMode.teleoperated, .autonomous, .test] where Self.matches(op, mode: mode) {
            set(op, for: mode)
        }
    }

    /// 打开页面或 OpMode 列表变化时：给还没有选择（或选择已不存在）的组各补一个默认值（该组的第一个），
    /// 和官方一样三个下拉框总有内容。
    mutating func fillDefaults(from all: [MRCOpModeInfo]) {
        for mode in [NIMode.teleoperated, .autonomous, .test] {
            let group = options(all, for: mode)
            guard let first = group.first else { continue }
            if let current = option(for: mode), group.contains(where: { $0.hash == current.hash }) { continue }
            set(first, for: mode)
        }
    }
}

/// OpModes 页：左边标题、三组 OpMode 下拉和折叠方块；右边是 Display | Alerts 切换条、内容卡片和弹出键。
struct FIRSTDSOpModesPage: View {
    @Bindable var model: DSModel
    @Binding var choice: FIRSTDSOpModeChoice
    let collapse: () -> Void
    @State private var tab: Tab = .display

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    enum Tab: String, CaseIterable {
        case display = "Display", alerts = "Alerts"
    }

    /// 右半（Display | Alerts）的本地原点在内容区 (240, 5)，即页面坐标的 195。
    private static let switchX: CGFloat = 240 - FIRSTDS.Layout.pagesX

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 左半：OpModes
            Rectangle()
                .fill(Color(sRGBHex: 0x2A2A2A))
                .firstDSFrame(CGRect(x: L.paneBorderX - L.pagesX, y: 0, width: 1, height: L.pagesHeight))
            Text("OpModes")
                .font(FIRSTDS.label(weight: .bold))
                .foregroundStyle(FIRSTDS.text)
                .firstDSFrame(CGRect(x: 0, y: 0, width: L.opModesPaneWidth, height: L.opModesHeaderHeight))
            FIRSTDSSquareButton(icon: .collapse, size: L.collapseSize, fill: FIRSTDS.control,
                                help: "Collapse tab page", action: collapse)
                .firstDSFrame(CGRect(origin: L.collapseOrigin, size: L.collapseSize), in: L.primaryPageRect)
            ForEach(Array(Self.groups.enumerated()), id: \.offset) { index, group in
                Text(group.title)
                    .font(FIRSTDS.label())
                    .foregroundStyle(FIRSTDS.text)
                    .padding(.leading, 2)
                    .firstDSFrame(CGRect(x: 0, y: L.opModeLabelTops[index] - L.pagesY,
                                         width: L.opModesPaneWidth, height: L.labelHeight))
                FIRSTDSPicker(
                    title: group.title,
                    id: \.hash,
                    selection: group.binding(for: self),
                    options: choice.options(model.opModes, for: group.mode),
                    label: \.name,
                    color: { FIRSTDSReadout.color(argb: $0.textColor) },
                    size: L.opModeFieldSize,
                    enabled: !model.enabled && !model.practiceActive && !model.aiControlLocked
                        && (group.mode == .teleoperated || !choice.options(model.opModes, for: group.mode).isEmpty),
                    litWhenEmpty: group.mode == .teleoperated
                )
                .firstDSFrame(CGRect(x: 0, y: L.opModeFieldTops[index] - L.pagesY,
                                     width: L.opModesPaneWidth, height: L.fieldHeight))
            }

            // 右半：Display | Alerts
            switchStrip
        }
        .onAppear { choice.fillDefaults(from: model.opModes) }
    }

    private struct Group {
        let title: String
        let mode: NIMode

        /// 下拉框按 OpMode 的 hash 认选项；写回时按 hash 找回完整的 OpMode。
        @MainActor
        func binding(for page: FIRSTDSOpModesPage) -> Binding<UInt64?> {
            let all = page.model.opModes
            return Binding(
                get: { page.choice.option(for: mode)?.hash },
                set: { hash in
                    page.choice.set(hash.flatMap { target in all.first { $0.hash == target } }, for: mode)
                    if page.model.mode == mode, let op = page.choice.option(for: mode) {
                        page.model.selectOpMode(op)
                    }
                })
        }
    }

    /// 官方顺序：TeleOperated、Autonomous、Utility。
    private static let groups: [Group] = [
        Group(title: "TeleOperated", mode: .teleoperated),
        Group(title: "Autonomous", mode: .autonomous),
        Group(title: "Utility", mode: .test),
    ]

    /// Display | Alerts：两页签居中，选中的加粗、下面一条蓝色线；内容卡片 (245, 30)、190×165，右上角一枚弹出键。
    private var switchStrip: some View {
        ZStack(alignment: .topLeading) {
            FIRSTDSCard {
                if tab == .display {
                    FIRSTDSDisplayText(model: model)
                } else {
                    FIRSTDSAlertsTable(model: model)
                }
            }
            .firstDSFrame(CGRect(x: 5, y: 25, width: 190, height: 165))
            HStack(spacing: 0) {
                switchTab(.display)
                switchTab(.alerts)
            }
            .firstDSFrame(CGRect(x: 31, y: -5, width: 133, height: 30))
            FIRSTDSSquareButton(icon: .popOut, size: L.cornerButtonSize, fill: FIRSTDS.control,
                                help: tab == .display ? "Pop out display" : "Pop out alerts") {}
                .firstDSFrame(L.opModesPopOut.offsetBy(dx: -(Self.switchX + L.pagesX), dy: -L.pagesY))
        }
        .firstDSFrame(CGRect(x: Self.switchX, y: 0, width: 195, height: L.pagesHeight))
    }

    private func switchTab(_ item: Tab) -> some View {
        Button { tab = item } label: {
            VStack(spacing: 0) {
                // 文字框在 7…23，选中的一页在 26…28 有一条 2pt 蓝线。
                Text(item.rawValue)
                    .font(FIRSTDS.label(weight: tab == item ? .bold : .regular))
                    .foregroundStyle(tab == item ? FIRSTDS.text : FIRSTDS.muted)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: 16, alignment: .center)
                    .padding(.top, 7)
                Spacer(minLength: 3)
                Rectangle()
                    .fill(tab == item ? FIRSTDS.accent : .clear)
                    .frame(width: item == .display ? 46 : 38, height: 2)
                Spacer(minLength: 0)
            }
            .frame(width: item == .display ? 70 : 62, height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(tab == item ? .isSelected : [])
    }
}
