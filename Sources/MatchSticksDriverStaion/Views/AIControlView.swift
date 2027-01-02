import SwiftUI
import AppKit
import UniformTypeIdentifiers
import DSCore

// MARK: - 全局常驻 AI 状态徽章（置于 DSStatusBar，跨页面常驻，点击直达「AI 控制与权限」）

struct AIStatusBadge: View {
    let presentation: AIBadgePresentation
    var action: () -> Void = {}
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: presentation.symbol)
                    .font(.system(size: 12, weight: .semibold))
                Text(presentation.label)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                if let detail = presentation.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            presentation.prominent
                                ? Color.white.opacity(0.22)
                                : presentation.tone.color.opacity(0.14),
                            in: Capsule()
                        )
                }
            }
            .foregroundStyle(presentation.prominent ? Color.white : DSTheme.accessibleForeground(for: presentation.tone.color))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(backgroundFill, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    presentation.prominent ? Color.clear : presentation.tone.color.opacity(hovering ? 0.45 : 0.25)
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tr("打开「AI 控制与权限」页面"))
        .accessibilityLabel(accessibilityText)
        .accessibilityHint(tr("点击前往 AI 控制与权限页面"))
    }

    private var backgroundFill: Color {
        if presentation.prominent {
            return presentation.tone.color.opacity(hovering ? 0.9 : 1.0)
        }
        if hovering {
            return presentation.tone.color.opacity(0.16)
        }
        return presentation.tone.color.opacity(0.10)
    }

    private var accessibilityText: String {
        if let detail = presentation.detail, !detail.isEmpty {
            return tr("%@，%@", presentation.label, detail)
        }
        return presentation.label
    }
}

// MARK: - 按需展开区域标识

enum AIControlSection: Hashable, Sendable {
    case guardrails
    case audit
    case cli
}

// MARK: - 「AI 控制与权限」主页面（ADR-0025 原生 SwiftUI 控制台）

struct AIControlView: View {
    let model: DSModel
    var openPermissions: () -> Void = {}
    var skipInitialAuditReload = false

    @State private var draft = AIPolicyDraft()
    @State private var draftDirty = false
    @State private var draftValidationError: String? = nil

    @State private var auditPagination: AIAuditPaginationState
    @State private var auditDecisionFilter: AIAuditDecision? = nil

    @State private var guardrailsExpanded: Bool
    @State private var auditExpanded: Bool
    @State private var cliExpanded: Bool
    @State private var hoveredGuardrailsHeader = false
    @State private var hoveredLevel: AIPermissionLevel?

    @ObservedObject private var language = LanguageManager.shared

    init(
        model: DSModel,
        openPermissions: @escaping () -> Void = {},
        initialAuditPagination: AIAuditPaginationState = AIAuditPaginationState(),
        skipInitialAuditReload: Bool = false,
        initialExpandedSections: Set<AIControlSection> = []
    ) {
        self.model = model
        self.openPermissions = openPermissions
        self.skipInitialAuditReload = skipInitialAuditReload
        self._auditPagination = State(initialValue: initialAuditPagination)
        self._guardrailsExpanded = State(initialValue: initialExpandedSections.contains(.guardrails))
        self._auditExpanded = State(initialValue: initialExpandedSections.contains(.audit))
        self._cliExpanded = State(initialValue: initialExpandedSections.contains(.cli))
    }

    private var snapshot: AIControlSnapshot { model.aiState }

    private var isControlling: Bool {
        snapshot.owner != nil || (snapshot.safety.enabled && snapshot.activeLease != nil)
    }

    private var hasPendingApprovals: Bool {
        !snapshot.pendingApprovals.isEmpty
    }

    private var heroBorderColor: Color {
        if isControlling || hasPendingApprovals {
            return DSTheme.warning.opacity(0.60)
        }
        if snapshot.activeBreakerCoolingSecondsRemaining != nil || (model.aiLastError?.isEmpty == false) {
            return DSTheme.danger.opacity(0.45)
        }
        return DSTheme.line
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                heroControlCard
                if hasPendingApprovals {
                    approvalQueuePanel
                }
                liveActivityPanel
                permissionsPanel
                auditDisclosurePanel
                cliDisclosurePanel
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(DSTheme.canvas)
        .onAppear {
            model.refreshAIState()
            if !draftDirty { draft.load(from: snapshot.policy) }
            if !skipInitialAuditReload { reloadAuditFromStart() }
            if model.aiCLIHealth == nil {
                _ = model.runAICLIAction(.health)
            }
            if model.aiCLIHealth?.pathIssueReason != nil {
                cliExpanded = true
            }
        }
        .onChange(of: snapshot.policy) { _, newPolicy in
            if !draftDirty { draft.load(from: newPolicy) }
        }
        .onChange(of: model.aiCLIHealth?.pathIssueReason) { _, issue in
            if issue != nil { cliExpanded = true }
        }
    }

    // MARK: 1. 顶部核心状态与紧急控制卡（集成单行物理安全底线）

    private var heroControlCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 12) {
                        heroHeadlineAndFacts
                        Spacer(minLength: 8)
                        heroActionButtons
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        heroHeadlineAndFacts
                        heroActionButtons
                    }
                }

                leaseAndCountdownStrip

                if snapshot.idleDowngraded {
                    inlineNotice(
                        symbol: "clock.arrow.circlepath",
                        color: DSTheme.warning,
                        text: tr("长时间无指令已触发空闲自动撤权：配置档位 %@，当前生效档位已降为 %@。需在机器人失能空闲后重新应用策略恢复。",
                                 AIControlStrings.shortLevelName(snapshot.configuredLevel),
                                 AIControlStrings.shortLevelName(snapshot.effectiveLevel))
                    )
                }

                if let cooling = snapshot.activeBreakerCoolingSecondsRemaining {
                    inlineNotice(
                        symbol: "flame.fill",
                        color: DSTheme.danger,
                        text: tr("检测到短时重复被拒（重试风暴），熔断冷却中：剩余 %.1f 秒（窗口内拒绝 %d 次）。",
                                 cooling, snapshot.breakerRejectionsInWindow)
                    )
                }

                if let error = model.aiLastError, !error.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DSTheme.danger)
                            .padding(.top, 1)
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundStyle(DSTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button(tr("关闭提示")) { model.clearAILastError() }
                            .buttonStyle(DSActionStyle())
                    }
                    .padding(10)
                    .background(DSTheme.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.danger.opacity(0.35)))
                }
            }
            .padding(16)

            Divider()

            physicalSafetyFloorBar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(DSTheme.card.opacity(0.65))
        }
        .background(DSTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(heroBorderColor, lineWidth: isControlling || hasPendingApprovals ? 1.5 : 1)
        )
    }

    private var heroHeadlineAndFacts: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(heroStatusColor)
                    .frame(width: 8, height: 8)
                Text(heroHeadlineText)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DSTheme.textPrimary)
                    .lineLimit(1)
                if snapshot.idleDowngraded {
                    DSBadge(
                        text: "\(AIControlStrings.shortLevelName(snapshot.configuredLevel)) → \(AIControlStrings.shortLevelName(snapshot.effectiveLevel))",
                        color: DSTheme.warning,
                        symbol: "arrow.down.circle.fill"
                    )
                } else {
                    DSBadge(
                        text: AIControlStrings.shortLevelName(snapshot.effectiveLevel),
                        color: snapshot.effectiveLevel == .off ? DSTheme.textSecondary : DSTheme.accent,
                        symbol: snapshot.effectiveLevel == .off ? "lock.slash" : "shield.lefthalf.filled"
                    )
                }
            }

            HStack(spacing: 10) {
                compactInlineFact(
                    symbol: snapshot.listening ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash",
                    text: snapshot.listening ? tr("IPC 监听中") : tr("IPC 未监听"),
                    color: snapshot.listening ? DSTheme.successText : DSTheme.textSecondary
                )
                Text("·").foregroundStyle(DSTheme.textSecondary.opacity(0.6))
                compactInlineFact(
                    symbol: "terminal",
                    text: tr("会话 %d/4", snapshot.sessions.count),
                    color: snapshot.sessions.isEmpty ? DSTheme.textSecondary : DSTheme.textPrimary
                )
                Text("·").foregroundStyle(DSTheme.textSecondary.opacity(0.6))
                compactInlineFact(
                    symbol: "network",
                    text: snapshot.target ?? tr("未连接"),
                    color: snapshot.safety.connected && snapshot.safety.loopback ? DSTheme.textPrimary : DSTheme.textSecondary,
                    monospaced: snapshot.target != nil
                )
            }
        }
    }

    private var heroHeadlineText: String {
        if isControlling {
            let mode = snapshot.activeLease.map { AIControlStrings.modeName(raw: $0.mode) }
                ?? AIControlStrings.modeName(snapshot.safety.mode)
            return tr("AI 控车中 · %@", mode)
        }
        if hasPendingApprovals {
            return tr("等待人工审批 (%d)", snapshot.pendingApprovals.count)
        }
        if snapshot.paused && snapshot.configuredLevel != .off {
            return tr("AI 已暂停")
        }
        if snapshot.listening {
            return tr("AI 监听中")
        }
        if snapshot.configuredLevel != .off {
            return tr("待启动监听")
        }
        return tr("AI 关闭")
    }

    private var heroStatusColor: Color {
        if isControlling { return DSTheme.warning }
        if hasPendingApprovals { return DSTheme.warning }
        if snapshot.paused && snapshot.configuredLevel != .off { return DSTheme.warning }
        if snapshot.listening { return DSTheme.success }
        if snapshot.configuredLevel != .off { return DSTheme.accent }
        return DSTheme.textSecondary
    }

    private func compactInlineFact(symbol: String, text: String, color: Color, monospaced: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(color)
            Text(text)
                .font(monospaced ? .system(size: 11, weight: .medium, design: .monospaced) : .system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }

    private var heroActionButtons: some View {
        HStack(spacing: 8) {
            if snapshot.configuredLevel != .off && !snapshot.listening {
                Button {
                    if model.startAIListening() {
                        reloadAuditFromStart()
                        _ = model.runAICLIAction(.health)
                    }
                } label: {
                    Label(tr("启动监听"), systemImage: "play.circle")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
                .help(tr("在受保护的本机 IPC 端点启动监听（仅当前用户可访问）。"))
            }

            if snapshot.paused && snapshot.configuredLevel != .off {
                Button {
                    if model.resumeAI() { reloadAuditFromStart() }
                } label: {
                    Label(tr("恢复 AI"), systemImage: "play.fill")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
                .help(tr("在安全门就绪且机器人失能空闲时恢复 AI 权限，不会重放旧指令。"))
            } else {
                Button {
                    if model.pauseAI() { reloadAuditFromStart() }
                } label: {
                    Label(tr("暂停 AI"), systemImage: "pause.fill")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.warning, prominent: isControlling))
                .disabled(snapshot.configuredLevel == .off && !model.enabled && !model.aiEngaged)
                .help(tr("立即失能并冻结后续控制指令，保留策略与只读会话。"))
            }

            Button {
                if model.cutOffAI() {
                    draftDirty = false
                    draft.load(from: .default)
                    reloadAuditFromStart()
                    _ = model.runAICLIAction(.health)
                }
            } label: {
                Label(tr("紧急切断 AI"), systemImage: "xmark.octagon.fill")
            }
            .buttonStyle(DSActionStyle(color: DSTheme.danger, prominent: true))
            .help(tr("立即失能、清零虚拟输入、作废全部审批、断开所有 CLI 会话并将档位重置为 Off。"))
        }
    }

    private var leaseAndCountdownStrip: some View {
        Group {
            if let lease = snapshot.activeLease {
                let renewalMax = max(snapshot.policy.guardrails.leaseIntervalSeconds, 0.05)
                let renewalRem = max(0, snapshot.leaseSecondsRemaining ?? 0)
                let hardMax = max(min(lease.requestedDuration, snapshot.policy.guardrails.maxEnableDurationSeconds), 0.1)
                let hardRem = max(0, snapshot.hardStopSecondsRemaining ?? 0)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Label(tr("活跃使能租约 #%d", Int(lease.id)), systemImage: "timer")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DSTheme.warningText)
                        Text(tr("会话：%@ · 模式：%@ · 目标：%@",
                                snapshot.owner ?? "—",
                                AIControlStrings.modeName(raw: lease.mode),
                                lease.target))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(DSTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) {
                            countdownMeter(
                                title: tr("心跳续约剩余 (Dead-man)"),
                                remaining: renewalRem,
                                total: renewalMax,
                                tint: renewalRem < renewalMax * 0.35 ? DSTheme.danger : DSTheme.warning
                            )
                            countdownMeter(
                                title: tr("单次使能硬上限剩余"),
                                remaining: hardRem,
                                total: hardMax,
                                tint: hardRem <= 2 ? DSTheme.danger : DSTheme.accent
                            )
                        }
                        VStack(spacing: 8) {
                            countdownMeter(
                                title: tr("心跳续约剩余 (Dead-man)"),
                                remaining: renewalRem,
                                total: renewalMax,
                                tint: renewalRem < renewalMax * 0.35 ? DSTheme.danger : DSTheme.warning
                            )
                            countdownMeter(
                                title: tr("单次使能硬上限剩余"),
                                remaining: hardRem,
                                total: hardMax,
                                tint: hardRem <= 2 ? DSTheme.danger : DSTheme.accent
                            )
                        }
                    }
                }
                .padding(10)
                .background(DSTheme.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.warning.opacity(0.32)))
            } else if let idleRem = snapshot.activeIdleSecondsRemaining {
                let idleTotal = max(snapshot.policy.guardrails.idleRevokeSeconds, 1)
                HStack(spacing: 14) {
                    countdownMeter(
                        title: tr("空闲自动撤权倒计时"),
                        remaining: idleRem,
                        total: idleTotal,
                        tint: DSTheme.accent
                    )
                    if let lastStop = snapshot.lastStop, !lastStop.isEmpty {
                        Text(tr("最近停机：%@", AIControlStrings.stopReasonText(lastStop)))
                            .font(.system(size: 11))
                            .foregroundStyle(DSTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
            } else {
                HStack(spacing: 10) {
                    Label(tr("当前无活跃使能租约"), systemImage: "timer")
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                    if let nextStep = idleNextStepHint {
                        Text("·").foregroundStyle(DSTheme.textSecondary.opacity(0.5))
                        Text(nextStep)
                            .font(.system(size: 11))
                            .foregroundStyle(DSTheme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let lastStop = snapshot.lastStop, !lastStop.isEmpty {
                        Text(tr("最近停机：%@", AIControlStrings.stopReasonText(lastStop)))
                            .font(.system(size: 11))
                            .foregroundStyle(DSTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DSTheme.line))
            }
        }
    }

    private var idleNextStepHint: String? {
        if snapshot.configuredLevel == .off {
            return tr("选择权限档位并应用后即可启动监听。")
        }
        if !snapshot.listening {
            return tr("配置已就绪，点击「启动监听」接入 CLI。")
        }
        return nil
    }

    private func countdownMeter(title: String, remaining: Double, total: Double, tint: Color) -> some View {
        let ratio = total > 0 ? min(1, max(0, remaining / total)) : 0
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DSTheme.textSecondary)
                Spacer(minLength: 8)
                Text(formatDuration(remaining))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(DSTheme.textPrimary)
            }
            ProgressView(value: ratio)
                .tint(tint)
                .controlSize(.small)
                .accessibilityLabel(title)
                .accessibilityValue(formatDuration(remaining))
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 1b. 单行物理安全底线（不可关闭；异常时醒目提示并给出权限入口）

    private var physicalSafetyFloorBar: some View {
        let estopOK = !snapshot.safety.estop && !snapshot.safety.remoteEstop
        let targetOK = snapshot.safety.connected && snapshot.safety.loopback && snapshot.safety.monitored
        let estopText = snapshot.safety.estop
            ? tr("本地急停")
            : (snapshot.safety.remoteEstop ? tr("远端急停") : tr("无急停"))
        let targetText: String = {
            if !snapshot.safety.monitored { return tr("监控不可用") }
            if snapshot.safety.connected && snapshot.safety.loopback { return "127.0.0.1" }
            return tr("非回环或未连接")
        }()

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                safetyFloorLabel
                safetyPill(label: tr("急停监听"), value: snapshot.safety.globalStopReady ? tr("已就绪") : tr("未就绪"), ok: snapshot.safety.globalStopReady)
                safetyPill(label: tr("看门狗"), value: snapshot.safety.watchdogHealthy ? tr("正常") : tr("异常"), ok: snapshot.safety.watchdogHealthy)
                safetyPill(label: tr("急停"), value: estopText, ok: estopOK)
                safetyPill(label: tr("回环与监控"), value: targetText, ok: targetOK, neutralWhenDisconnected: snapshot.safety.monitored && !snapshot.safety.connected)
                Spacer(minLength: 0)
                if !snapshot.safety.globalStopReady {
                    Button(tr("权限与帮助"), action: openPermissions)
                        .buttonStyle(DSActionStyle(color: DSTheme.accent))
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    safetyFloorLabel
                    Spacer(minLength: 0)
                    if !snapshot.safety.globalStopReady {
                        Button(tr("权限与帮助"), action: openPermissions)
                            .buttonStyle(DSActionStyle(color: DSTheme.accent))
                    }
                }
                HStack(spacing: 8) {
                    safetyPill(label: tr("急停监听"), value: snapshot.safety.globalStopReady ? tr("已就绪") : tr("未就绪"), ok: snapshot.safety.globalStopReady)
                    safetyPill(label: tr("看门狗"), value: snapshot.safety.watchdogHealthy ? tr("正常") : tr("异常"), ok: snapshot.safety.watchdogHealthy)
                    safetyPill(label: tr("急停"), value: estopText, ok: estopOK)
                    safetyPill(label: tr("回环与监控"), value: targetText, ok: targetOK, neutralWhenDisconnected: snapshot.safety.monitored && !snapshot.safety.connected)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var safetyFloorLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill")
                .font(.system(size: 10))
                .foregroundStyle(DSTheme.textSecondary)
            Text(tr("物理安全底线"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DSTheme.textSecondary)
        }
        .help(tr("不可关闭；AI 无法修改策略或复位急停。"))
    }

    private func safetyPill(label: String, value: String, ok: Bool, neutralWhenDisconnected: Bool = false) -> some View {
        let color: Color = ok ? DSTheme.success : (neutralWhenDisconnected ? DSTheme.textSecondary : DSTheme.danger)
        let foregroundColor = DSTheme.accessibleForeground(for: color)
        let symbol = ok ? "checkmark.circle.fill" : (neutralWhenDisconnected ? "circle" : "exclamationmark.triangle.fill")
        return HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(foregroundColor)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
            Text(value)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ok ? DSTheme.textPrimary : foregroundColor)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            ok ? DSTheme.surface : color.opacity(neutralWhenDisconnected ? 0.08 : 0.12),
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(ok ? DSTheme.line : color.opacity(neutralWhenDisconnected ? 0.25 : 0.45))
        )
    }

    // MARK: 2. 人工审批队列（有待批请求时置顶醒目展示，无请求时不占空间）

    private var approvalQueuePanel: some View {
        DSPanel(title: tr("人工审批队列")) {
            VStack(spacing: 10) {
                ForEach(snapshot.pendingApprovals) { item in
                    approvalCard(item)
                }
            }
        }
        .trailingAccessory {
            DSBadge(
                text: tr("%d / %d 待批", snapshot.pendingApprovals.count, AIApprovalQueue.capacity),
                color: DSTheme.warning,
                symbol: "hand.raised.fill"
            )
        }
    }

    private func approvalCard(_ item: AIPendingApprovalEntry) -> some View {
        let ratio = min(1, max(0, item.secondsRemaining / AIApprovalQueue.pendingTTL))
        let canApprove = !snapshot.paused
            && snapshot.arbitration != .physical
            && snapshot.effectiveLevel > .readOnly
            && snapshot.safety.connected
            && snapshot.safety.loopback
            && snapshot.safety.globalStopReady
            && snapshot.safety.monitored
            && snapshot.safety.watchdogHealthy
            && !snapshot.safety.estop
            && !snapshot.safety.remoteEstop

        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                DSBadge(text: item.actionTitle, color: DSTheme.warning, symbol: "hand.raised.fill")
                Text(item.method)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                Text(item.summaryLine)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DSTheme.textPrimary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(String(format: "%.1f s", item.secondsRemaining))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(item.secondsRemaining < 8 ? DSTheme.danger : DSTheme.warningText)
            }

            ProgressView(value: ratio)
                .tint(item.secondsRemaining < 8 ? DSTheme.danger : DSTheme.warning)
                .controlSize(.small)
                .accessibilityLabel(tr("审批剩余时间"))
                .accessibilityValue(String(format: "%.1f s", item.secondsRemaining))

            HStack(spacing: 12) {
                Text(tr("目标：%@", item.target))
                Text(tr("会话：%@", item.session))
                if let leaseID = item.leaseID {
                    Text(tr("租约：#%d", Int(leaseID)))
                }
                Spacer(minLength: 0)
                DSBadge(text: tr("不可信外部参数"), color: DSTheme.textSecondary, symbol: "exclamationmark.shield")
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(DSTheme.textSecondary)

            Text(item.paramsText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(DSTheme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DSTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DSTheme.line))

            HStack(spacing: 10) {
                Button {
                    if model.decideAIApproval(id: item.id, approve: true) {
                        reloadAuditFromStart()
                    }
                } label: {
                    Label(tr("批准"), systemImage: "checkmark")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.success, prominent: true))
                .disabled(!canApprove)
                .help(canApprove ? tr("批准该次请求（一次性短令牌仅原请求可消费）")
                                 : tr("当前安全前置未满足或已暂停，无法批准。"))

                Button {
                    if model.decideAIApproval(id: item.id, approve: false) {
                        reloadAuditFromStart()
                    }
                } label: {
                    Label(tr("拒绝请求"), systemImage: "xmark")
                }
                .buttonStyle(DSActionStyle())

                Spacer(minLength: 0)

                Button {
                    if model.cutOffAI() {
                        draftDirty = false
                        draft.load(from: .default)
                        reloadAuditFromStart()
                    }
                } label: {
                    Label(tr("紧急切断"), systemImage: "xmark.octagon.fill")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.danger))
            }
        }
        .padding(12)
        .background(DSTheme.warning.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.warning.opacity(0.45)))
    }

    // MARK: 3. 运行状态与实际结果（合并会话、仲裁、虚拟输入对照、NT4 调参写入）

    private var liveActivityPanel: some View {
        DSPanel(title: tr("运行状态与结果")) {
            VStack(alignment: .leading, spacing: 12) {
                // 紧凑执行摘要：模式 + 最近指令 + 实体手柄仲裁 + 活跃会话
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        arbitrationPill
                        compactMetricInline(label: tr("当前控制模式"), value: AIControlStrings.modeName(snapshot.safety.mode))
                        compactMetricInline(label: tr("最近指令"), value: snapshot.lastCommand ?? tr("无"), monospaced: snapshot.lastCommand != nil)
                        Spacer(minLength: 0)
                        sessionsInlineSummary
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            arbitrationPill
                            compactMetricInline(label: tr("当前控制模式"), value: AIControlStrings.modeName(snapshot.safety.mode))
                            compactMetricInline(label: tr("最近指令"), value: snapshot.lastCommand ?? tr("无"), monospaced: snapshot.lastCommand != nil)
                        }
                        sessionsInlineSummary
                    }
                }

                if snapshot.arbitration == .physical {
                    inlineNotice(
                        symbol: "gamecontroller.fill",
                        color: DSTheme.warning,
                        text: snapshot.arbitration.detail
                    )
                }

                if !snapshot.sessions.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(snapshot.sessions) { session in
                            HStack(spacing: 8) {
                                DSBadge(
                                    text: session.id,
                                    color: session.id == snapshot.owner ? DSTheme.warning : DSTheme.accent,
                                    symbol: "terminal"
                                )
                                Text(session.clientName.isEmpty ? tr("未命名客户端") : session.clientName)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if session.truncated {
                                    Text(tr("（已截断，原始 %d 字节）", Int(session.originalByteCount)))
                                        .font(.system(size: 10))
                                        .foregroundStyle(DSTheme.textSecondary)
                                }
                                Spacer(minLength: 0)
                                if session.id == snapshot.owner {
                                    DSBadge(text: tr("当前控车"), color: DSTheme.warning, symbol: "bolt.fill")
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DSTheme.line))
                        }
                    }
                }

                if !snapshot.activeVirtualSlots.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(snapshot.activeVirtualSlots) { slot in
                            HStack(spacing: 10) {
                                DSBadge(text: tr("槽位 %d", slot.slot), color: DSTheme.accent, symbol: "gamecontroller")
                                Text(tr("轴：%@", slot.sample.formattedAxes))
                                Text(tr("按键：%@", slot.sample.formattedButtons))
                                Text(tr("POV：%@", slot.sample.formattedPOVs))
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(DSTheme.accentDim, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }

                if snapshot.inputHistory.isEmpty && snapshot.ntWrites.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 11))
                            .foregroundStyle(DSTheme.textSecondary)
                        Text(tr("暂无虚拟输入与 NT4 写入"))
                            .font(.system(size: 12))
                            .foregroundStyle(DSTheme.textSecondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 7))
                } else {
                    if !snapshot.inputHistory.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text(tr("虚拟输入"))
                                    .font(.system(size: 12, weight: .semibold))
                                DSBadge(text: "\(snapshot.inputHistory.count)", color: DSTheme.accent, symbol: "gamecontroller")
                                Spacer(minLength: 0)
                            }
                            VStack(spacing: 6) {
                                ForEach(Array(snapshot.inputHistory.reversed())) { entry in
                                    inputHistoryRow(entry)
                                }
                            }
                        }
                    }

                    if !snapshot.ntWrites.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text(tr("NT4 写入"))
                                    .font(.system(size: 12, weight: .semibold))
                                DSBadge(text: "\(snapshot.ntWrites.count)", color: DSTheme.accent, symbol: "slider.horizontal.3")
                                Spacer(minLength: 0)
                            }
                            VStack(spacing: 6) {
                                ForEach(Array(snapshot.ntWrites.reversed())) { entry in
                                    ntWriteRow(entry)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var arbitrationPill: some View {
        DSBadge(
            text: snapshot.arbitration.title,
            color: arbitrationColor(snapshot.arbitration),
            symbol: snapshot.arbitration.symbol
        )
    }

    private func compactMetricInline(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
            Text(value)
                .font(monospaced ? .system(size: 11, weight: .semibold, design: .monospaced) : .system(size: 11, weight: .semibold))
                .foregroundStyle(DSTheme.textPrimary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var sessionsInlineSummary: some View {
        if snapshot.sessions.isEmpty {
            Text(tr("无已认证会话"))
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
        }
    }

    private func inputHistoryRow(_ entry: AIInputHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Text("#\(entry.id)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                Text(tr("槽位 %d", entry.slot))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                Text(entry.session)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if entry.wasClamped {
                    DSBadge(text: tr("已限幅裁剪"), color: DSTheme.warning, symbol: "scissors")
                }
                Spacer(minLength: 0)
                if entry.sent != nil {
                    DSBadge(text: tr("已观测到 UDP 发送"), color: DSTheme.success, symbol: "paperplane.fill")
                } else {
                    DSBadge(text: tr("未观测到发送"), color: DSTheme.textSecondary, symbol: "clock")
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    inputStageBox(title: tr("AI 请求值"), sample: entry.requested, tint: DSTheme.textSecondary)
                    inputStageBox(title: tr("服务端限幅值"), sample: entry.applied, tint: entry.wasClamped ? DSTheme.warningText : DSTheme.accent)
                    inputSentStageBox(sample: entry.sent)
                }
                VStack(alignment: .leading, spacing: 6) {
                    inputStageBox(title: tr("AI 请求值"), sample: entry.requested, tint: DSTheme.textSecondary)
                    inputStageBox(title: tr("服务端限幅值"), sample: entry.applied, tint: entry.wasClamped ? DSTheme.warningText : DSTheme.accent)
                    inputSentStageBox(sample: entry.sent)
                }
            }
        }
        .padding(9)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DSTheme.line))
    }

    private func inputStageBox(title: String, sample: AIInputSample, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(tr("轴：%@", sample.formattedAxes))
            Text(tr("按键：%@ · POV：%@", sample.formattedButtons, sample.formattedPOVs))
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(DSTheme.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .background(DSTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
    }

    private func inputSentStageBox(sample: AIInputSample?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(tr("实际发送值 (NI 量化)"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(sample != nil ? DSTheme.successText : DSTheme.textSecondary)
            if let sample {
                Text(tr("轴：%@", sample.formattedAxes))
                Text(tr("按键：%@ · POV：%@", sample.formattedButtons, sample.formattedPOVs))
            } else {
                Text(tr("尚未观测到 UDP 出帧（null）"))
                    .foregroundStyle(DSTheme.textSecondary)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(DSTheme.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .background(DSTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
    }

    private func ntWriteRow(_ entry: AINTWriteEntry) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Text(entry.topic)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if entry.topicTruncated {
                    Text(tr("（主题已截断）"))
                        .font(.system(size: 10))
                        .foregroundStyle(DSTheme.textSecondary)
                }
                Spacer(minLength: 8)
                Text(entry.beforeText ?? tr("未知（null）"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                    .textSelection(.enabled)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DSTheme.textSecondary)
                Text(entry.afterText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DSTheme.textPrimary)
                    .textSelection(.enabled)
                Text(entry.session)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 92, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.topic)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Text(entry.session)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(DSTheme.textSecondary)
                }
                HStack(spacing: 6) {
                    Text(entry.beforeText ?? tr("未知（null）"))
                        .foregroundStyle(DSTheme.textSecondary)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10))
                        .foregroundStyle(DSTheme.textSecondary)
                    Text(entry.afterText)
                        .fontWeight(.semibold)
                }
                .font(.system(size: 11, design: .monospaced))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DSTheme.line))
    }

    // MARK: 4. 权限档位与按需展开的安全护栏

    private var permissionsPanel: some View {
        let change = draft.changeSummary(against: snapshot.policy, effectiveLevel: snapshot.effectiveLevel)
        let guardrailsEditable = draft.level == .simOnly || draft.level == .askBeforeAct

        return DSPanel(title: tr("权限配置")) {
            VStack(alignment: .leading, spacing: 12) {
                // 紧凑 2×3 档位切换器（保留全部 6 档，避免孤行和文本截断）
                let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    ForEach(AIPermissionLevel.allCases, id: \.self) { level in
                        compactLevelChip(level)
                    }
                }

                // 单行当前选中档位说明
                Text(AIControlStrings.levelSubtitle(draft.level))
                    .font(.system(size: 11))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let validation = draftValidationError {
                    inlineNotice(symbol: "exclamationmark.circle.fill", color: DSTheme.danger, text: validation)
                }

                // 提交栏
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        policyCommitStatus(change: change)
                        Spacer(minLength: 8)
                        policyCommitButtons(change: change)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        policyCommitStatus(change: change)
                        policyCommitButtons(change: change)
                    }
                }

                Divider()

                // 按需展开的详细安全护栏
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        guardrailsExpanded.toggle()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: guardrailsExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DSTheme.textSecondary)
                                .frame(width: 12)
                            Text(tr("详细安全护栏"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(DSTheme.textPrimary)
                            Text(guardrailsSummaryLine)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(DSTheme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(hoveredGuardrailsHeader ? DSTheme.hover.opacity(0.65) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveredGuardrailsHeader = $0 }

                    if guardrailsExpanded {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: 18) {
                                numericGuardrailsColumn(editable: guardrailsEditable)
                                toggleGuardrailsColumn(editable: guardrailsEditable)
                            }
                            VStack(alignment: .leading, spacing: 14) {
                                numericGuardrailsColumn(editable: guardrailsEditable)
                                toggleGuardrailsColumn(editable: guardrailsEditable)
                            }
                        }

                        HStack(spacing: 8) {
                            lockedGuardrailTag(tr("允许控制真机：锁定关闭"))
                            lockedGuardrailTag(tr("重启机器人程序：锁定关闭"))
                            lockedGuardrailTag(tr("重启 roboRIO：锁定关闭"))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private var guardrailsSummaryLine: String {
        if draft.level == .off {
            return tr("已关闭所有 AI 接口")
        }
        if draft.level == .readOnly {
            let idleVal = Double(draft.idleRevokeText.trimmingCharacters(in: .whitespacesAndNewlines))
            return tr("仅只读 · 空闲 %@", idleVal.map(formatDuration) ?? "\(draft.idleRevokeText)s")
        }
        let maxVal = Double(draft.maxEnableDurationText.trimmingCharacters(in: .whitespacesAndNewlines))
        let idleVal = Double(draft.idleRevokeText.trimmingCharacters(in: .whitespacesAndNewlines))
        return tr("最长 %@ · 限幅 %d%% · 空闲 %@",
                  maxVal.map(formatDuration) ?? "\(draft.maxEnableDurationText)s",
                  Int(draft.maxStickPercent.rounded()),
                  idleVal.map(formatDuration) ?? "\(draft.idleRevokeText)s")
    }

    private func compactLevelChip(_ level: AIPermissionLevel) -> some View {
        let locked = !AIPolicyDraft.desktopAllowedLevels.contains(level)
        let selected = draft.level == level
        let activeNow = snapshot.configuredLevel == level
        let hovered = !locked && !selected && hoveredLevel == level

        return Button {
            guard !locked else { return }
            draft.selectLevel(level)
            draftDirty = true
            draftValidationError = nil
        } label: {
            HStack(spacing: 6) {
                if activeNow && !locked {
                    Circle()
                        .fill(DSTheme.success)
                        .frame(width: 6, height: 6)
                }
                Text(AIControlStrings.levelTitle(level))
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                if locked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(DSTheme.textSecondary)
                } else if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected && !locked ? DSTheme.accentDim : (hovered ? DSTheme.hover : DSTheme.card),
                        in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(selected && !locked ? DSTheme.accent.opacity(0.65) : DSTheme.line)
            )
            .opacity(locked ? 0.52 : 1.0)
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .onHover { inside in
            if inside && !locked { hoveredLevel = level } else if hoveredLevel == level { hoveredLevel = nil }
        }
        .help(AIControlStrings.levelSubtitle(level))
        .accessibilityLabel(AIControlStrings.levelTitle(level))
        .accessibilityValue(locked ? tr("已锁定，暂未开放") : (selected ? tr("已选择") : tr("未选择")))
        .accessibilityAddTraits(selected && !locked ? .isSelected : [])
    }

    private func numericGuardrailsColumn(editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(tr("单次使能时长上限（秒）"))
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    TextField("0", text: Binding(
                        get: { draft.maxEnableDurationText },
                        set: { draft.maxEnableDurationText = $0; draftDirty = true; draftValidationError = nil }
                    ))
                    .textFieldStyle(DSTextFieldStyle(font: .system(size: 12, design: .monospaced)))
                    .frame(width: 84)
                    .disabled(!editable)
                    .accessibilityLabel(tr("单次使能时长上限（秒）"))
                }
                if editable {
                    HStack(spacing: 6) {
                        ForEach([3, 5, 15, 60, 300], id: \.self) { sec in
                            Button("\(sec)s") {
                                draft.maxEnableDurationText = "\(sec)"
                                draftDirty = true
                                draftValidationError = nil
                            }
                            .buttonStyle(DSActionStyle())
                        }
                    }
                }
            }

            HStack {
                Text(tr("心跳续约周期（秒）"))
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                TextField("1", text: Binding(
                    get: { draft.leaseIntervalText },
                    set: { draft.leaseIntervalText = $0; draftDirty = true; draftValidationError = nil }
                ))
                .textFieldStyle(DSTextFieldStyle(font: .system(size: 12, design: .monospaced)))
                .frame(width: 84)
                .disabled(!editable)
                .accessibilityLabel(tr("心跳续约周期（秒）"))
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(tr("虚拟摇杆输出限幅"))
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text("\(Int(draft.maxStickPercent.rounded()))%")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                }
                Slider(
                    value: Binding(
                        get: { draft.maxStickPercent },
                        set: { draft.maxStickPercent = $0.rounded(); draftDirty = true; draftValidationError = nil }
                    ),
                    in: 0...100,
                    step: 5
                )
                .tint(DSTheme.accent)
                .disabled(!editable)
                .accessibilityLabel(tr("虚拟摇杆输出限幅"))
                .accessibilityValue("\(Int(draft.maxStickPercent.rounded()))%")
                if editable {
                    HStack(spacing: 6) {
                        ForEach([25, 50, 75, 100], id: \.self) { pct in
                            Button("\(pct)%") {
                                draft.maxStickPercent = Double(pct)
                                draftDirty = true
                                draftValidationError = nil
                            }
                            .buttonStyle(DSActionStyle())
                        }
                    }
                }
            }

            HStack {
                Text(tr("空闲自动撤权（秒）"))
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                TextField("600", text: Binding(
                    get: { draft.idleRevokeText },
                    set: { draft.idleRevokeText = $0; draftDirty = true; draftValidationError = nil }
                ))
                .textFieldStyle(DSTextFieldStyle(font: .system(size: 12, design: .monospaced)))
                .frame(width: 84)
                .disabled(draft.level == .off)
                .accessibilityLabel(tr("空闲自动撤权（秒）"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggleGuardrailsColumn(editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text(tr("允许的模式白名单"))
                    .font(.system(size: 12, weight: .medium))
                DSMultiSelectControl(
                    title: tr("允许的模式白名单"),
                    selection: Binding(
                        get: { draft.allowedModes },
                        set: { draft.allowedModes = $0; draftDirty = true; draftValidationError = nil }
                    ),
                    options: [
                        DSSelectOption(value: AIRobotMode.teleop, label: tr("遥控"), isEnabled: editable),
                        DSSelectOption(value: AIRobotMode.autonomous, label: tr("自动"), isEnabled: editable),
                        DSSelectOption(value: AIRobotMode.test, label: tr("测试"), isEnabled: editable),
                        DSSelectOption(value: AIRobotMode.practice, label: tr("练习赛"), isEnabled: false),
                    ]
                )
            }

            guardrailToggleRow(
                title: tr("允许发送虚拟手柄输入"),
                isOn: Binding(
                    get: { draft.allowVirtualInput },
                    set: { draft.allowVirtualInput = $0; draftDirty = true; draftValidationError = nil }
                ),
                disabled: !editable
            )

            guardrailToggleRow(
                title: tr("允许写入机器人调参数据 (NT4)"),
                isOn: Binding(
                    get: { draft.allowNT4Write },
                    set: { draft.allowNT4Write = $0; draftDirty = true; draftValidationError = nil }
                ),
                disabled: !editable
            )

            if draft.allowNT4Write || !draft.nt4PrefixesText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("NT4 写入主题前缀白名单"))
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                    TextField(tr("例如 /Tuning/, /SmartDashboard/"), text: Binding(
                        get: { draft.nt4PrefixesText },
                        set: { draft.nt4PrefixesText = $0; draftDirty = true; draftValidationError = nil }
                    ), axis: .vertical)
                    .textFieldStyle(DSTextFieldStyle(font: .system(size: 12, design: .monospaced)))
                    .lineLimit(2...3)
                    .disabled(!editable)
                    .accessibilityLabel(tr("NT4 写入主题前缀白名单"))
                }
            }

            guardrailToggleRow(
                title: tr("每次使能前人工确认"),
                subtitle: draft.level == .askBeforeAct ? tr("逐次审批档位下始终开启") : nil,
                isOn: Binding(
                    get: { draft.level == .askBeforeAct ? true : draft.requirePerEnableApproval },
                    set: { draft.requirePerEnableApproval = $0; draftDirty = true; draftValidationError = nil }
                ),
                disabled: !editable || draft.level == .askBeforeAct
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func guardrailToggleRow(title: String, subtitle: String? = nil, isOn: Binding<Bool>, disabled: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .medium))
                if let subtitle {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(DSTheme.textSecondary)
                }
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(DSTheme.accent)
                .disabled(disabled)
        }
    }

    private func lockedGuardrailTag(_ title: String) -> some View {
        Label(title, systemImage: "lock.fill")
            .font(.system(size: 11))
            .foregroundStyle(DSTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(DSTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DSTheme.line))
    }

    @ViewBuilder
    private func policyCommitStatus(change: (hasChanges: Bool, requiresIdle: Bool, isTightening: Bool)?) -> some View {
        if let change, change.hasChanges {
            if change.requiresIdle {
                Label(tr("待应用：放宽权限需失能空闲。"), systemImage: "info.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DSTheme.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if change.isTightening {
                Label(tr("待应用：收紧权限将立即生效并同步失能。"), systemImage: "shield.checkmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DSTheme.accentText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(tr("当前生效"))
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
        }
    }

    private func policyCommitButtons(change: (hasChanges: Bool, requiresIdle: Bool, isTightening: Bool)?) -> some View {
        HStack(spacing: 8) {
            if snapshot.configuredLevel > .readOnly {
                Button(tr("一键降回只读")) {
                    if model.applyAIPolicy(.headlessReadOnly) {
                        draftDirty = false
                        draft.load(from: model.aiState.policy)
                        draftValidationError = nil
                        reloadAuditFromStart()
                    }
                }
                .buttonStyle(DSActionStyle())
                .help(tr("立即同步失能并将权限降为标准 Read-Only。"))
            }
            if draftDirty {
                Button(tr("还原")) {
                    draft.load(from: snapshot.policy)
                    draftDirty = false
                    draftValidationError = nil
                }
                .buttonStyle(DSActionStyle())
            }
            Button(tr("应用策略")) {
                commitPolicyDraft()
            }
            .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
            .disabled(change?.hasChanges != true)
        }
    }

    private func commitPolicyDraft() {
        switch draft.buildPolicy() {
        case .failure(let error):
            draftValidationError = error.message
            guardrailsExpanded = true
        case .success(let proposed):
            draftValidationError = nil
            if model.applyAIPolicy(proposed) {
                draftDirty = false
                draft.load(from: model.aiState.policy)
                reloadAuditFromStart()
                _ = model.runAICLIAction(.health)
            }
        }
    }

    // MARK: 5. 审计日志（默认折叠，支持分页、本页筛选与 JSONL 导出）

    private var auditDisclosurePanel: some View {
        let page = model.aiAuditPage
        let pageNumber = auditPagination.pageNumber
        let isExpanded = auditExpanded || page.errorMessage != nil || auditPagination.exportMessage != nil
        let filteredRecords: [AIAuditEntry] = {
            guard let filter = auditDecisionFilter else { return page.records }
            return page.records.filter { $0.decision == filter }
        }()

        return disclosureCard(
            title: tr("审计日志"),
            summary: auditSummaryText(page: page, pageNumber: pageNumber),
            summaryTone: page.errorMessage != nil ? DSTheme.danger : DSTheme.textSecondary,
            isExpanded: isExpanded,
            toggle: { auditExpanded.toggle() }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        auditControlsLeft(pageNumber: pageNumber)
                        Spacer(minLength: 8)
                        auditControlsRight(page: page)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        auditControlsLeft(pageNumber: pageNumber)
                        auditControlsRight(page: page)
                    }
                }

                // 本页判定筛选条（不影响导出锚定语义）
                HStack(spacing: 6) {
                    Text(tr("筛选本页"))
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                    auditFilterChip(label: tr("全部"), decision: nil)
                    auditFilterChip(label: tr("放行"), decision: .allowed)
                    auditFilterChip(label: tr("拒绝"), decision: .denied)
                    auditFilterChip(label: tr("失败"), decision: .failed)
                    auditFilterChip(label: tr("事件"), decision: .event)
                    Spacer(minLength: 0)
                    if auditDecisionFilter != nil {
                        Text(tr("显示 %d / %d 条", filteredRecords.count, page.records.count))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(DSTheme.textSecondary)
                    }
                }

                if let msg = auditPagination.exportMessage, !msg.isEmpty {
                    inlineNotice(
                        symbol: auditPagination.exportIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        color: auditPagination.exportIsError ? DSTheme.danger : DSTheme.success,
                        text: msg
                    )
                }

                if let err = page.errorMessage {
                    inlineNotice(symbol: "exclamationmark.triangle.fill", color: DSTheme.danger, text: err)
                } else if !page.hasAuditLog && page.records.isEmpty {
                    Text(tr("尚未生成审计日志（首次启动 AI 监听后自动记录）。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                } else if filteredRecords.isEmpty {
                    Text(tr("本页没有审计记录。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                } else {
                    VStack(spacing: 6) {
                        ForEach(filteredRecords) { record in
                            auditRow(record)
                        }
                    }
                }
            }
        }
    }

    private func auditSummaryText(page: AIAuditPageResult, pageNumber: Int) -> String {
        if page.errorMessage != nil { return tr("读取失败") }
        if !page.hasAuditLog && page.records.isEmpty { return tr("尚未生成") }
        return tr("第 %d 页 · %d 条", pageNumber, page.records.count)
    }

    private func auditFilterChip(label: String, decision: AIAuditDecision?) -> some View {
        let selected = auditDecisionFilter == decision
        return Button(label) {
            auditDecisionFilter = decision
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: selected ? .semibold : .medium))
        .foregroundStyle(selected ? DSTheme.accent : DSTheme.textSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(selected ? DSTheme.accentDim : DSTheme.card, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(selected ? DSTheme.accent.opacity(0.55) : DSTheme.line)
        )
    }

    private func auditControlsLeft(pageNumber: Int) -> some View {
        HStack(spacing: 8) {
            Text(tr("每页条数"))
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
            DSSegmentedControl(
                title: tr("每页条数"),
                selection: Binding(
                    get: { auditPagination.pageSize },
                    set: { newSize in
                        let request = auditPagination.selectPageSize(newSize)
                        model.loadAIAuditPage(before: request.before, limit: request.limit)
                    }
                ),
                options: [
                    DSSelectOption(value: 20, label: "20"),
                    DSSelectOption(value: 50, label: "50"),
                    DSSelectOption(value: 100, label: "100"),
                ]
            )
            .frame(width: 156)

            Text(tr("第 %d 页", pageNumber))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DSTheme.textSecondary)
        }
    }

    private func auditControlsRight(page: AIAuditPageResult) -> some View {
        HStack(spacing: 6) {
            Button(tr("刷新"), systemImage: "arrow.clockwise") {
                reloadAuditFromStart()
            }
            .buttonStyle(DSActionStyle())

            Button(tr("上一页"), systemImage: "chevron.left") {
                guard let request = auditPagination.stepPrevious() else { return }
                model.loadAIAuditPage(before: request.before, limit: request.limit)
            }
            .buttonStyle(DSActionStyle())
            .disabled(!auditPagination.canGoPrevious)

            Button(tr("下一页"), systemImage: "chevron.right") {
                guard let request = auditPagination.stepNext(from: page) else { return }
                model.loadAIAuditPage(before: request.before, limit: request.limit)
            }
            .buttonStyle(DSActionStyle())
            .disabled(page.nextBefore == nil || page.errorMessage != nil)

            Button(tr("导出 JSONL…"), systemImage: "square.and.arrow.up") {
                exportCurrentAuditPage(page: page)
            }
            .buttonStyle(DSActionStyle())
            .disabled(page.records.isEmpty || page.errorMessage != nil)
        }
    }

    private func auditRow(_ record: AIAuditEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Text("#\(record.seq)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: true, vertical: false)
                Text(Self.auditTimeFormatter.string(from: record.time))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: true, vertical: false)
                DSBadge(
                    text: AIControlStrings.decisionLabel(record.decision),
                    color: decisionColor(record.decision),
                    symbol: decisionSymbol(record.decision)
                )
                Text(record.action)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(tr("会话：%@", record.session))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            if let code = record.errorCode, !code.isEmpty {
                let reasonSuffix = record.reason.map { " · \($0)" } ?? ""
                Text("\(code)\(reasonSuffix)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DSTheme.danger)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let reason = record.reason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !record.paramsText.isEmpty {
                Text(record.paramsText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(8)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DSTheme.line))
    }

    private func reloadAuditFromStart() {
        let request = auditPagination.resetToFirstPage()
        model.loadAIAuditPage(before: request.before, limit: request.limit)
    }

    private func exportCurrentAuditPage(page: AIAuditPageResult) {
        switch model.exportDisplayedAIAuditPage(page) {
        case .failure(let error):
            auditPagination.setExportStatus(message: error.message, isError: true)
            auditExpanded = true
        case .success(let payload):
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = "ai-audit-page-\(auditPagination.pageNumber).jsonl"
            panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .plainText]
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            do {
                try Data(payload.jsonl.utf8).write(to: destination, options: .atomic)
                auditPagination.setExportStatus(
                    message: tr("已导出当前页审计日志（JSONL）：%@", destination.lastPathComponent),
                    isError: false
                )
            } catch {
                auditPagination.setExportStatus(
                    message: tr("写入导出文件失败：%@", error.localizedDescription),
                    isError: true
                )
            }
        }
    }

    // MARK: 6. CLI 安装与健康诊断（默认折叠，路径异常时自动展开）

    private var cliDisclosurePanel: some View {
        let report = model.aiCLIHealth
        let isExpanded = cliExpanded || report?.pathIssueReason != nil

        return disclosureCard(
            title: tr("CLI 安装与健康"),
            summary: cliSummaryText(report: report),
            summaryTone: cliSummaryColor(report: report),
            isExpanded: isExpanded,
            toggle: { cliExpanded.toggle() }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        cliPathStatusCard(report: report)
                        ipcHostHealthCard(report: report)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        cliPathStatusCard(report: report)
                        ipcHostHealthCard(report: report)
                    }
                }

                if let reason = report?.pathIssueReason {
                    inlineNotice(
                        symbol: "exclamationmark.triangle.fill",
                        color: DSTheme.warning,
                        text: AIControlStrings.cliPathIssueText(reason)
                    )
                } else if let report, report.installed && !report.onPath {
                    inlineNotice(
                        symbol: "terminal",
                        color: DSTheme.accent,
                        text: tr("CLI 符号链接已安装，但 ~/.local/bin 不在当前 PATH 中。请自行在 shell 配置中加入 ~/.local/bin（本应用不会修改您的启动脚本）。")
                    )
                } else if let report, report.shadowed {
                    inlineNotice(
                        symbol: "exclamationmark.triangle.fill",
                        color: DSTheme.warning,
                        text: tr("PATH 中靠前目录存在同名 msds-ai-cli，可能遮蔽本应用安装的受管链接。")
                    )
                }

                HStack(spacing: 8) {
                    Button(tr("检查健康状态"), systemImage: "stethoscope") {
                        _ = model.runAICLIAction(.health)
                    }
                    .buttonStyle(DSActionStyle())

                    Button(tr("安装 CLI"), systemImage: "square.and.arrow.down") {
                        _ = model.runAICLIAction(.install)
                    }
                    .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
                    .disabled(report?.binaryAvailable != true || report?.installed == true)

                    Button(tr("卸载 CLI"), systemImage: "trash") {
                        _ = model.runAICLIAction(.uninstall)
                    }
                    .buttonStyle(DSActionStyle())
                    .disabled(report?.installed != true)

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func cliSummaryText(report: AICLIHealthReport?) -> String {
        guard let report else { return tr("未检查") }
        if report.pathIssueReason != nil { return tr("路径异常") }
        if report.healthy { return tr("正常") }
        if !report.installed { return tr("未安装") }
        return tr("需关注")
    }

    private func cliSummaryColor(report: AICLIHealthReport?) -> Color {
        guard let report else { return DSTheme.textSecondary }
        if report.pathIssueReason != nil { return DSTheme.danger }
        if report.healthy { return DSTheme.successText }
        return DSTheme.warningText
    }

    private func cliPathStatusCard(report: AICLIHealthReport?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(tr("随包 CLI 与 PATH 状态"))
                .font(.system(size: 12, weight: .semibold))
            if let report {
                diagnosticRow(
                    tr("随包二进制 (MatchSticksDriverStaionCLI)"),
                    value: report.binaryAvailable == nil ? tr("未检出（路径异常）")
                        : (report.binaryAvailable == true ? tr("可用") : tr("未随包提供")),
                    ok: report.binaryAvailable == true
                )
                diagnosticRow(tr("受管链接 (~/.local/bin/msds-ai-cli)"),
                              value: report.installed ? tr("已安装") : tr("未安装"),
                              ok: report.installed)
                diagnosticRow(tr("位于 PATH 中"),
                              value: report.onPath ? tr("是") : tr("否"),
                              ok: report.onPath)
                diagnosticRow(tr("同名遮蔽"),
                              value: report.shadowed ? tr("检测到遮蔽") : tr("无"),
                              ok: !report.shadowed)
                diagnosticRow(tr("CLI 整体健康"),
                              value: report.healthy ? tr("正常") : tr("需关注"),
                              ok: report.healthy)
            } else {
                Text(tr("点击「检查健康状态」读取诊断结果。"))
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
    }

    private func ipcHostHealthCard(report: AICLIHealthReport?) -> some View {
        let listening = report?.listening ?? snapshot.listening
        let tokenReady = report?.tokenReady ?? false
        let sessions = report?.authenticatedSessions ?? snapshot.sessions.count

        return VStack(alignment: .leading, spacing: 7) {
            Text(tr("本机 IPC 宿主连接诊断"))
                .font(.system(size: 12, weight: .semibold))
            diagnosticRow(tr("IPC 监听状态"),
                          value: listening ? tr("监听中") : tr("未监听"),
                          ok: listening)
            diagnosticRow(tr("会话凭据一致 (0600)"),
                          value: tokenReady ? tr("一致") : tr("未就绪"),
                          ok: tokenReady)
            diagnosticRow(tr("已认证连接数"),
                          value: "\(sessions) / 4",
                          ok: sessions > 0)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
    }

    private func diagnosticRow(_ label: String, value: String, ok: Bool) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(ok ? DSTheme.successText : DSTheme.textPrimary)
        }
    }

    // MARK: - 通用视觉辅助

    private func disclosureCard<Content: View>(
        title: String,
        summary: String,
        summaryTone: Color,
        isExpanded: Bool,
        toggle: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DSTheme.textSecondary)
                        .frame(width: 12)
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DSTheme.textPrimary)
                    Spacer(minLength: 8)
                    Text(summary)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(summaryTone)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(AIDisclosureHeaderButtonStyle())

            if isExpanded {
                Divider()
                content()
                    .padding(16)
            }
        }
        .background(DSTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DSTheme.line))
    }

    private func inlineNotice(symbol: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(DSTheme.accessibleForeground(for: color))
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(DSTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(color.opacity(0.3)))
    }

    private func arbitrationColor(_ mode: AIArbitrationMode) -> Color {
        switch mode {
        case .physical: return DSTheme.warning
        case .virtual: return DSTheme.accent
        case .neutral: return DSTheme.textSecondary
        }
    }

    private func decisionColor(_ decision: AIAuditDecision) -> Color {
        switch decision {
        case .allowed: return DSTheme.success
        case .denied: return DSTheme.warning
        case .failed: return DSTheme.danger
        case .event: return DSTheme.textSecondary
        }
    }

    private func decisionSymbol(_ decision: AIAuditDecision) -> String {
        switch decision {
        case .allowed: return "checkmark.circle.fill"
        case .denied: return "hand.raised.fill"
        case .failed: return "xmark.circle.fill"
        case .event: return "circle.fill"
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        if clamped >= 60 {
            let mins = Int(clamped) / 60
            let secs = Int(clamped) % 60
            return String(format: "%d:%02d", mins, secs)
        }
        return String(format: "%.1f s", clamped)
    }

    private static let auditTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}

private struct AIDisclosureHeaderButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? DSTheme.hover : (hovering ? DSTheme.hover.opacity(0.6) : .clear))
            .onHover { hovering = $0 }
    }
}
