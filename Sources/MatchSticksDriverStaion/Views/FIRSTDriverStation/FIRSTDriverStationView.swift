import SwiftUI
import DSCore

/// Mini Driver Station 的 FIRST Driver Station 界面：两侧图标栏 + 中间内容。
///
/// 官方主界面截图里，左栏第一块（OpModes）和右栏第一块（图表）同时是红的——所以它是左右两栏：
/// 左栏选左边显示哪一页，右栏选右边显示哪一页。左边是 OpModes 页时，右边就是右栏选中的那一页
/// （默认图表，占掉余下的宽度）；左边切到手柄 / 设置 / 日志时，那一页占满两栏之间的全部宽度。
/// 右栏后三项的含义是按图标猜的（没有官方截图可对照）：列表 = OpMode 清单，显示 = 暂不可用（置灰），
/// 告警 = 机器人上报的错误 / 警告。
struct FIRSTDriverStationView: View {
    @Bindable var model: DSModel
    let flow: DriverStationWindowFlow
    let refresh: RobotRefreshFlow
    @State private var leftPage: Page = .opModes
    @State private var rightPage: Page = .chart

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    enum Page: Hashable {
        case opModes, gamepad, settings, log, chart, list, display, alerts

        var icon: FIRSTDSIcon {
            switch self {
            case .opModes: return .opModes
            case .gamepad: return .gamepad
            case .settings: return .settings
            case .log: return .log
            case .chart: return .chart
            case .list: return .list
            case .display: return .display
            case .alerts: return .alerts
            }
        }

        var available: Bool { self != .display }

        var title: String {
            switch self {
            case .opModes: return "OpModes"
            case .gamepad: return "Gamepads"
            case .settings: return "Settings"
            case .log: return "Log"
            case .chart: return "Chart"
            case .list: return "OpModes List"
            case .display: return "Display"
            case .alerts: return "Alerts"
            }
        }
    }

    static let leftRail: [Page] = [.opModes, .gamepad, .settings, .log]
    static let rightRail: [Page] = [.chart, .list, .display, .alerts]

    /// 整页不缩放时需要的最小宽度：两侧图标栏 + 左栏固定部分 + 一张看得清的右栏图表（300）。
    /// 窗口比它窄时（只会发生在测试或极小的屏上）整页等比缩小，所有控件都还在、都还能点。
    static let requiredWidth: CGFloat = (FIRSTDS.Layout.railWidth + FIRSTDS.Layout.railInset * 2) * 2
        + FIRSTDS.Layout.contentInset + FIRSTDS.Layout.fixedPartWidth + 300 + FIRSTDS.Layout.chartGapTrailing

    var body: some View {
        GeometryReader { geo in
            let scale = min(1, geo.size.width / Self.requiredWidth)
            content
                .frame(width: max(geo.size.width, Self.requiredWidth), height: geo.size.height, alignment: .topLeading)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        // 这套界面只有深色：系统外观是浅色时，文本框、滚动条这类系统控件也按深色画，
        // 否则浅色外观下的纯文本框会露出白底。
        .environment(\.colorScheme, .dark)
    }

    private var content: some View {
        HStack(spacing: 0) {
            rail(Self.leftRail) { leftPage = $0 }
            pageContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            rail(Self.rightRail) { rightPage = $0 }
        }
        .background(FIRSTDS.background)
        .onChange(of: model.commState) { _, _ in
            refresh.noteCommStateChange()
        }
        .task(id: refresh.generation) {
            guard refresh.isRefreshing else { return }
            try? await Task.sleep(for: .seconds(RobotRefreshFlow.maxSpinInterval))
            refresh.settle()
        }
    }

    private func rail(_ pages: [Page], select: @escaping (Page) -> Void) -> some View {
        VStack(spacing: L.railGap) {
            ForEach(pages, id: \.self) { item in
                railTile(item, selected: isSelected(item), select: select)
            }
        }
        .padding(.horizontal, L.railInset)
        .padding(.top, 1)
        .frame(width: L.railWidth + L.railInset * 2)
    }

    private func isSelected(_ item: Page) -> Bool {
        if Self.leftRail.contains(item) { return leftPage == item }
        return rightPage == item
    }

    private func railTile(_ item: Page, selected: Bool, select: @escaping (Page) -> Void) -> some View {
        Button { select(item) } label: {
            FIRSTDSIconView(icon: item.icon)
                .frame(width: L.railWidth, height: L.railTileHeight)
                .background(selected ? FIRSTDS.accent : FIRSTDS.button,
                            in: RoundedRectangle(cornerRadius: L.railTileRadius, style: .continuous))
                .opacity(item.available ? 1 : 0.45)
                .contentShape(RoundedRectangle(cornerRadius: L.railTileRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!item.available)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var pageContent: some View {
        if leftPage == .opModes {
            FIRSTDSMainPage(model: model, refresh: refresh,
                            openPermissions: { flow.send(.permissionsRequested) }) {
                rightPane
            }
        } else {
            switch leftPage {
            case .gamepad:
                FIRSTDSGamepadPage(model: model)
            case .settings:
                FIRSTDSSettingsPage(model: model)
            case .log:
                FIRSTDSLogPage(model: model)
            case .chart, .list, .display, .alerts:
                FIRSTDSEmptyPage(text: "Not available")
            case .opModes:
                EmptyView()
            }
        }
    }

    /// 右栏选中的那一页：占 OpModes 页右边余下的宽度。
    @ViewBuilder private var rightPane: some View {
        switch rightPage {
        case .chart:
            FIRSTDSChart(battery: model.commConnected ? model.batteryHistory : [],
                         lostPackets: model.commConnected ? model.lossHistory.map(\.loss) : [],
                         cpu: model.macCPUHistory.map(\.systemPercent))
        case .list:
            FIRSTDSOpModeListPage(model: model)
        case .alerts:
            FIRSTDSAlertsPage(model: model)
        case .display:
            FIRSTDSEmptyPage(text: "Not available")
        case .opModes, .gamepad, .settings, .log:
            EmptyView()
        }
    }
}

/// OpMode 清单：名字 / 分组 / 说明三列。
struct FIRSTDSOpModeListPage: View {
    let model: DSModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("Name").frame(width: 160, alignment: .leading)
                Text("Group").frame(width: 90, alignment: .leading)
                Text("Description").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
            .foregroundStyle(FIRSTDS.muted)
            .padding(.horizontal, 10)
            .frame(height: 22)
            if model.opModes.isEmpty {
                Text("No OpModes")
                    .font(FIRSTDS.label())
                    .foregroundStyle(FIRSTDS.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(model.opModes, id: \.hash) { op in
                            HStack(spacing: 0) {
                                Text(op.name).foregroundStyle(FIRSTDSReadout.color(argb: op.textColor))
                                Text(op.group).foregroundStyle(FIRSTDS.text)
                                Text(op.description).foregroundStyle(FIRSTDS.text).lineLimit(1).truncationMode(.tail)
                            }
                            .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                            .padding(.horizontal, 10)
                            .frame(height: 20)
                        }
                    }
                }
            }
        }
        .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.cardRadius, style: .continuous))
    }
}

struct FIRSTDSEmptyPage: View {
    let text: String
    var body: some View {
        Text(text)
            .font(FIRSTDS.label())
            .foregroundStyle(FIRSTDS.muted)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.cardRadius, style: .continuous))
    }
}
