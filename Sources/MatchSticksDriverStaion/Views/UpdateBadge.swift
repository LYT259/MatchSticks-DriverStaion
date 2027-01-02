import SwiftUI
import DSCore

// MARK: - 更新角标（主窗口标题栏右端的窗口操作区，紧邻「迷你驾驶台」按钮；见 WindowChromeControls）
//
// 形态（2026-11-29，ADR-0008）：检查更新完全静默，发现新版立即后台下载（无需点击）。
// 下载中 = 蓝底白字的百分比小胶囊（只有百分比，无进度条、无展开 / 收起）；
// 下载就绪 = 蓝色圆形下载图标（箭头 + 底横），点击一下 = 请求安装，无第二下确认：
// UpdateCenter.requestRestartAndRelaunch 在点击时刻现场求值 UpdateSafetyGate。
// 使能中 / 通信活跃 / 急停锁存时直接显示锁（按实时安全门状态），点击无效，tooltip 说明原因；
// 条件解除后自动变回下载图标。安装中 = 浅蓝圆形同一图标（「即将重启」）。
// idle / checking / failed 完全隐藏（失败静默，网络恢复后自动重试）。
// 配色只用 DSTheme，动画只用系统默认（.default），不自造颜色与时长。

struct UpdateBadge: View {
    let flow: UpdateFlowModel
    let onTap: () -> Void
    @State private var hovering = false

    var body: some View {
        Group {
            switch flow.phase {
            case .downloading:
                percentPill
                    .help(tr("正在后台下载新版本 %d%%（自动进行，无需操作）", flow.progressPercent))
            case .ready:
                let blocked = flow.gateBlockedNow
                Button(action: onTap) {
                    circle(blocked: blocked, installing: false)
                }
                .buttonStyle(UpdateBadgeButtonStyle())
                .disabled(blocked)
                .onHover { hovering = !blocked && $0 }
                .help(blocked ? readyBlockedHelp : tr("新版本已下载完成，点击重启安装"))
                .accessibilityAddTraits(.isButton)
            case .installing:
                circle(blocked: false, installing: true)
                    .help(tr("正在安装更新，应用即将重启…"))
            case .checking, .idle, .failed:
                EmptyView()
            }
        }
        .animation(.default, value: flow.phase)
        .transition(.opacity)
    }

    private var readyBlockedHelp: String {
        tr("暂不能重启更新：%@。机器人使能中、通信活跃或急停锁存期间点击无效（安全门）。", flow.gateBlockReasonNow ?? "")
    }

    /// 下载中：蓝底白字百分比小胶囊（ChatGPT Desktop 式），只有百分比。
    private var percentPill: some View {
        Text("\(flow.progressPercent)%")
            .font(.system(size: 11.5, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .frame(minHeight: 20)
            .background(DSTheme.accent, in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tr("正在下载更新"))
            .accessibilityValue("\(flow.progressPercent)%")
    }

    /// 就绪 / 安装中：圆形下载图标（箭头 + 底横）；阻断时为中性底深灰锁（浅/深双外观对比度均 ≥4.7:1）。
    private func circle(blocked: Bool, installing: Bool) -> some View {
        let fill: Color = blocked ? DSTheme.button : (installing ? DSTheme.accentDim : DSTheme.accent)
        let stroke: Color = blocked ? DSTheme.line : (installing ? DSTheme.accent.opacity(0.35) : .clear)
        let iconColor: Color = blocked ? DSTheme.textSecondary : (installing ? DSTheme.accentText : .white)
        return ZStack {
            Circle().fill(fill)
            if !blocked && !installing && hovering {
                Circle().fill(Color.black.opacity(0.10))
            }
            Circle().strokeBorder(stroke)
            Image(systemName: blocked ? "lock.fill" : "arrow.down.to.line")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(iconColor)
        }
        .frame(width: 20, height: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(blocked ? tr("重启更新暂不可用") : tr("重启更新"))
    }
}

/// 禁用态不叠加 `.plain` 系统半透明衰减，保留阻断锁自身的高对比中性底与前景。
private struct UpdateBadgeButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(isEnabled && configuration.isPressed ? 0.94 : 1)
    }
}
