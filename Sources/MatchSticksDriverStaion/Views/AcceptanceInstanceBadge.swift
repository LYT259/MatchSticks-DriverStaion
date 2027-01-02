import SwiftUI
import DSCore

// MARK: 自动化测试实例的界面件（#619）
//
// 常驻标识挂在主窗口标题行（完整文案）与 Mini 标题栏附属区（紧凑形式）；重新打开提示浮在窗口内容上方、
// 只拦截自身区域的点击。两件都只在带验收钩子的实例上出现（AcceptanceInstanceContext.showsBadge /
// reopenPromptShown），正常启动的实例不构造它们。

/// 常驻标识：一眼看出这个窗口是自动化测试带验收参数启动的。
/// compact：Mini 标题栏空间有限，只留图标 +「已静音」；帮助与无障碍名称仍是完整文案。
struct AcceptanceInstanceBadge: View {
    let hooks: AcceptanceInstancePolicy.Hooks
    var compact = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: hooks.muted ? "speaker.slash.fill" : "testtube.2")
            Text(compact ? AcceptanceInstancePolicy.compactBadgeTitle(hooks) : AcceptanceInstancePolicy.badgeTitle(hooks))
        }
        .font(.system(size: 11, weight: .semibold))
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(DSTheme.warning, in: Capsule())
        .help(AcceptanceInstancePolicy.badgeHelp(hooks))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AcceptanceInstancePolicy.badgeTitle(hooks))
        .accessibilityIdentifier("acceptance-instance-badge")
    }
}

/// 重新打开提示：说明这是测试实例，并给出「退出并以正常模式重开」的出路。
/// SwiftUI 会把容器上的无障碍标识落到某个子节点上，这里给每个控件各自的可访问名称，测试按名称找。
struct AcceptanceReopenPrompt: View {
    let hooks: AcceptanceInstancePolicy.Hooks
    let model: DSModel
    /// 更新流：新版本已下载时退出即安装，会与重开抢着替换应用包，此时按钮不可用。
    let updateFlow: UpdateFlowModel
    let context: AcceptanceInstanceContext

    private var blockedReason: String? {
        if case .ready = updateFlow.phase {
            return context.relaunchBlockReason(model: model, updateReady: true)
        }
        return context.relaunchBlockReason(model: model, updateReady: false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(DSTheme.warningText)
                    .padding(.top, 2)
                Text(AcceptanceInstancePolicy.reopenMessage(hooks))
                    .font(.system(size: 13))
                    .foregroundStyle(DSTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("acceptance-reopen-message")
            if let blockedReason {
                Text(tr("现在不能重开：%@", blockedReason))
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("acceptance-relaunch-blocked-reason")
            }
            HStack(spacing: 10) {
                Button(tr("退出并以正常模式重开")) { context.relaunchInNormalMode() }
                    .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
                    .disabled(blockedReason != nil)
                    .accessibilityIdentifier("acceptance-relaunch-normal")
                Button(tr("留在此实例")) { context.dismissReopenPrompt() }
                    .buttonStyle(DSActionStyle())
                    .accessibilityIdentifier("acceptance-stay")
                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .frame(maxWidth: 520)
        .background(DSTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DSTheme.warning.opacity(0.6)))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }
}

/// 主窗口与 Mini 共用的挂载方式：提示只在显示时存在，放在内容顶部居中。
struct AcceptanceReopenPromptOverlay: View {
    let model: DSModel
    let updates: UpdateCenter
    let context: AcceptanceInstanceContext

    var body: some View {
        if context.reopenPromptShown {
            AcceptanceReopenPrompt(hooks: context.hooks, model: model, updateFlow: updates.flow, context: context)
                .padding(.top, 12)
        }
    }
}
