import SwiftUI
import DSCore
import Darwin

// MARK: - 外观选择：默认跟随系统，设置页可手动覆盖（浅色 / 深色），经 NSApp.appearance 全局生效
//
// 持久化与语言同属 UI 偏好：由 DSModel 的 appearanceMode didSet 写 SettingsStore（键 appearance），
// 启动时在持久化门控之前读回并应用（AUTO_SIM 会话同样按上次选择显示）。
// system 映射 nil = 撤销覆盖，应用随 macOS 外观切换；主窗口、迷你窗口、AppKit 弹层与
// DSTheme 的动态 NSColor 都从 NSApp.appearance 取色，故一处切换整体跟随。

/// 外观选择（持久化的值）：跟随系统 / 浅色 / 深色。
enum AppearanceMode: String, CaseIterable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    /// 写入 NSApp.appearance 的值；system 为 nil（撤销覆盖，恢复随系统）。
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    /// SwiftUI 色彩方案映射（宿主或测试需要 .preferredColorScheme 语义时用；system 为 nil）。
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// Opaque PathBlender-style surfaces with explicit light and dark palettes.
enum DSTheme {
    static let canvas = adaptive(0xF4F4F6, 0x19191B)
    static let surface = adaptive(0xFFFFFF, 0x232326)
    static let sidebar = adaptive(0xF1F1F3, 0x212124)
    static let card = adaptive(0xF5F5F7, 0x2B2B2F)
    static let button = adaptive(0xFFFFFF, 0x323237)
    static let buttonHover = adaptive(0xF3F3F6, 0x3C3C42)
    static let hover = adaptive(0xE6E6EB, 0x303035)
    static let line = adaptive(0xDEDEE3, 0x37373B)
    static let textPrimary = adaptive(0x232327, 0xEDEDF0)
    static let textSecondary = adaptive(0x68686F, 0xA1A1AA)
    static let accent = adaptive(0x007AFF, 0x0A84FF)
    static let accentText = accent
    static let accentDim = adaptive(0x007AFF, 0x0A84FF, lightAlpha: 0.10, darkAlpha: 0.18)
    static let segmentTrack = adaptive(0xE8E8ED, 0x19191C)
    static let segmentSelected = adaptive(0xFFFFFF, 0x45454B)
    static let focusRing = adaptive(0x006CDB, 0x64ACFF)
    static let success = adaptive(0x34C759, 0x30D158)
    static let successText = adaptive(0x1D7A36, 0x30D158)
    static let warning = adaptive(0xFF9500, 0xFF9F0A)
    static let warningText = adaptive(0xB25000, 0xFF9F0A)
    static let danger = adaptive(0xFF3B30, 0xFF453A)
    static let allianceBlue = accent
    static let allianceRed = danger

    /// Maps base warning/success fill tokens to WCAG AA (>= 4.5:1) foreground text/icon tokens on light surfaces.
    static func accessibleForeground(for color: Color) -> Color {
        if color == warning { return warningText }
        if color == success { return successText }
        return color
    }

    static func allianceColor(for station: AllianceStation) -> Color {
        switch station {
        case .red1, .red2, .red3: return allianceRed
        case .blue1, .blue2, .blue3: return allianceBlue
        }
    }

    private static func adaptive(_ light: UInt32, _ dark: UInt32, lightAlpha: Double = 1, darkAlpha: Double = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return rgb(isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }

    private static func rgb(_ hex: UInt32, alpha: Double) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha)
    }
}

struct DSPanel<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var fillHeight: Bool = false
    @ViewBuilder let content: Content
    /// 标题行右端的操作（如比赛时间线的「应用官方时序」）。为 nil 时标题行布局与原来完全一致。
    var trailing: AnyView? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !title.isEmpty {
                if let trailing {
                    HStack(alignment: .center, spacing: 12) {
                        titleBlock
                        Spacer(minLength: 0)
                        trailing
                    }
                } else {
                    titleBlock
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
        .background(DSTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DSTheme.line))
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 13, weight: .semibold))
            if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(DSTheme.textSecondary) }
        }
    }
}

extension DSPanel {
    /// 在面板标题行右端放一个操作控件，与标题同一行、贴面板右缘。
    func trailingAccessory<Accessory: View>(@ViewBuilder _ accessory: () -> Accessory) -> DSPanel {
        var panel = self
        panel.trailing = AnyView(accessory())
        return panel
    }
}

struct DSBadge: View {
    let text: String
    var color: Color = DSTheme.textSecondary
    var symbol: String = "circle.fill"
    var body: some View {
        let foreground = DSTheme.accessibleForeground(for: color)
        let tintBackground: Color = color == DSTheme.warningText
            ? DSTheme.warning
            : (color == DSTheme.successText ? DSTheme.success : color)
        Label(text, systemImage: symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(tintBackground.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct DSActionStyle: ButtonStyle {
    var color: Color = DSTheme.textPrimary
    var prominent = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let baseFill: Color = {
            if !isEnabled {
                return prominent ? DSTheme.button : DSTheme.card
            }
            if prominent { return color }
            return hovering ? DSTheme.buttonHover : DSTheme.button
        }()
        let disabledTint: Color = (!isEnabled && prominent) ? color.opacity(0.16) : .clear
        let borderColor: Color = {
            if !isEnabled {
                return prominent ? color.opacity(0.32) : DSTheme.line
            }
            return prominent ? Color.clear : DSTheme.line
        }()
        let foreground: Color = {
            if !isEnabled {
                return prominent ? DSTheme.textPrimary.opacity(0.68) : DSTheme.textSecondary.opacity(0.82)
            }
            return prominent ? Color.white : DSTheme.accessibleForeground(for: color)
        }()
        let interactionOverlay: Color = {
            guard isEnabled else { return .clear }
            if configuration.isPressed { return DSTheme.textPrimary.opacity(0.12) }
            if prominent && hovering { return Color.black.opacity(0.08) }
            return .clear
        }()
        return configuration.label
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 11).padding(.vertical, 5)
            .frame(minHeight: 30)
            .foregroundStyle(foreground)
            .background(baseFill, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).fill(disabledTint))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(borderColor))
            .overlay(RoundedRectangle(cornerRadius: 7).fill(interactionOverlay))
            .contentShape(RoundedRectangle(cornerRadius: 7))
            .onHover { hovering = isEnabled && $0 }
    }
}

struct DSMetric: View {
    let title: String
    let value: String
    var symbol: String = ""
    var color: Color = DSTheme.textPrimary
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if symbol.isEmpty {
                Text(title).font(.system(size: 12)).foregroundStyle(DSTheme.textSecondary)
            } else {
                Label(title, systemImage: symbol).font(.system(size: 12)).foregroundStyle(DSTheme.textSecondary)
            }
            Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit().foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DSEmptyState: View {
    let symbol: String
    let title: String
    var detail: String? = nil
    var minHeight: CGFloat = 180

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(DSTheme.textSecondary)
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DSTheme.textPrimary)
            if let detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: minHeight)
        .padding(20)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
@Observable
final class ConnectionDraft {
    enum Target: Equatable {
        case team(Int)
        case manualIP(String)
    }

    enum RadioTarget: Equatable {
        case automatic
        case manualIP(String)
    }

    private var loading = false
    var targetText = "" { didSet { if !loading { userEdited = true } } }
    var radioIPText = "" { didSet { if !loading { userEdited = true } } }
    var protocolKind: DSClient.ProtocolKind = .ni { didSet { if !loading { userEdited = true } } }
    var userEdited = false

    var parsedTarget: Target? { Self.parseTarget(targetText) }
    var parsedRadioTarget: RadioTarget? {
        let value = radioIPText.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .automatic }
        guard let target = Self.parseTarget(value), case .manualIP(let ip) = target else { return nil }
        return .manualIP(ip)
    }

    static func parseTarget(_ text: String) -> Target? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.contains(".") {
            var address = in_addr()
            guard inet_pton(AF_INET, value, &address) == 1 else { return nil }
            return .manualIP(value)
        }
        guard let team = Int(value), team >= 0 else { return nil }
        return .team(team)
    }

    func load(from model: DSModel) {
        loading = true
        let activeManualIP = model.effectiveManualIP
        targetText = activeManualIP.isEmpty ? String(model.teamNumber) : activeManualIP
        radioIPText = model.manualRadioIP
        protocolKind = model.effectiveProtocolKind
        userEdited = false
        loading = false
    }

    func hasChanges(comparedTo model: DSModel) -> Bool {
        guard protocolKind == model.effectiveProtocolKind,
              let target = parsedTarget,
              let radioTarget = parsedRadioTarget else { return true }
        let activeManualIP = model.effectiveManualIP
        let targetChanged: Bool
        switch target {
        case .team(let team):
            targetChanged = team != model.teamNumber || !activeManualIP.isEmpty
        case .manualIP(let ip):
            targetChanged = ip != activeManualIP
        }
        let radioChanged: Bool
        switch radioTarget {
        case .automatic:
            radioChanged = !model.manualRadioIP.isEmpty
        case .manualIP(let ip):
            radioChanged = ip != model.manualRadioIP
        }
        return targetChanged || radioChanged
    }

    @discardableResult
    func apply(to model: DSModel) -> Bool {
        guard !model.uiConnectionEditingLocked,
              let target = parsedTarget,
              let radioTarget = parsedRadioTarget else { return false }
        return model.applyConnectionSettings(
            target: target,
            protocolKind: protocolKind,
            radioTarget: radioTarget
        )
    }
}

extension NIMode {
    var localizedDisplayName: String {
        switch self {
        case .teleoperated: return tr("遥控")
        case .autonomous: return tr("自动")
        case .test: return tr("测试")
        }
    }
}

// Presentation only: all control decisions remain in DSModel / SafetyGate.
extension DSModel {
    var connectionDetail: String {
        switch commState {
        case .idle: return tr("尚未连接")
        case .searching: return tr("正在寻找机器人")
        case .connected(let host): return host
        }
    }

    var uiStatus: String {
        if estopEngaged || robotStatus.estop { return tr("急停已锁定") }
        if !watchdogHealthy { return tr("控制已冻结") }
        if !commConnected { return tr("未连接机器人") }
        if robotStatus.brownout { return tr("电池欠压") }
        if robotStatus.codeStarting { return tr("机器人程序启动中") }
        if enabled && !robotStatus.enabled { return tr("等待机器人使能") }
        if !enabled && robotStatus.enabled { return tr("等待机器人失能") }
        if robotStatus.enabled { return tr("已使能 · %@", mode.localizedDisplayName) }
        return tr("已失能")
    }

    var uiStatusColor: Color {
        if estopEngaged || robotStatus.estop { return DSTheme.danger }
        if !watchdogHealthy { return DSTheme.warning }
        guard commConnected else { return DSTheme.textSecondary }
        if robotStatus.brownout { return DSTheme.danger }
        if enabled != robotStatus.enabled { return DSTheme.warning }
        if robotStatus.enabled { return DSTheme.success }
        return DSTheme.textSecondary
    }

    var enableExplanation: String {
        if estopEngaged { return tr("急停已锁定；复位将请求重启机器人程序。") }
        if remoteEstopReported { return tr("机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。") }
        if !commConnected { return tr("先在「连接」页配置机器人。") }
        if !watchdogHealthy { return tr("界面心跳异常，使能输出已冻结。") }
        if !stopGateAllowsEnable { return globalStopExplanation }
        if enabled { return tr("运行中。按 Return 失能，按空格急停。") }
        if aiControlLocked { return tr("AI 控制或待审批进行中，请先暂停或切断 AI 后再手动使能。") }
        return ""
    }

    var globalStopExplanation: String {
        guard !stopGateAllowsEnable else { return "" }
        return shortcuts.globalStopUnavailableExplanation
    }

    /// 当前最优先展示的使能拒绝原因是否正是「全局急停监听未就绪」。
    /// 避免在显示急停锁存或未连接提示时紧邻出现无关的「权限与帮助」按钮。
    var isGlobalStopGatePrimaryBlocker: Bool {
        !estopEngaged && !remoteEstopReported && commConnected && watchdogHealthy && !stopGateAllowsEnable
    }

    var enableActionExplanation: String {
        enableExplanation.isEmpty ? tr("使能机器人（需已连接且无急停）") : enableExplanation
    }

    /// 机器人侧回传的急停（区别于本地锁存 estopEngaged）。
    /// 按钮可用性与 DSModel / SafetyGate 共用此状态，快捷键和 Practice 自动使能同样受门禁约束。
    var remoteEstopReported: Bool { commConnected && robotStatus.estop }

    /// 开始练习的门禁说明：能开始时为空；否则是与 Enable 同一道安全门的真实原因
    /// （未连接 / 远端急停 / 本地急停 / 心跳异常 / 急停监听未就绪 / 运行中），
    /// 外加 Practice 进行中、Timeout 进行中、准备时间不合法。
    var practiceStartRefusal: String {
        if practiceActive { return tr("Practice 进行中") }
        if timeoutActive { return tr("Timeout 进行中") }
        if aiControlLocked { return tr("AI 控制或待审批进行中，请先暂停或切断 AI。") }
        if estopEngaged || remoteEstopReported || !commConnected || !watchdogHealthy || !stopGateAllowsEnable || enabled {
            return enableExplanation
        }
        guard practicePreparationIsValid else {
            return tr("准备时间须为 0 秒或至少 %d 秒，才能完整播报", Int(PracticeCountdownPlan.minimumStartDelay))
        }
        return ""
    }

    /// 此刻能否开始练习；按钮禁用态、提示文字与 startPractice() 的拒绝日志都读它。
    var canStartPractice: Bool { practiceStartRefusal.isEmpty }

    var uiConnectionEditingLocked: Bool {
        enabled || (commConnected && robotStatus.enabled) || practiceActive || aiControlLocked
    }

    var practiceActive: Bool { practicePhase != .idle && practicePhase != .finished }
}
