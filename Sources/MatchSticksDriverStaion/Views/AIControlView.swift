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
            .foregroundStyle(presentation.prominent ? Color.white : presentation.tone.color)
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
            return "\(presentation.label)，\(detail)"
        }
        return presentation.label
    }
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

    @ObservedObject private var language = LanguageManager.shared

    init(
        model: DSModel,
        openPermissions: @escaping () -> Void = {},
        initialAuditPagination: AIAuditPaginationState = AIAuditPaginationState(),
        skipInitialAuditReload: Bool = false
    ) {
        self.model = model
        self.openPermissions = openPermissions
        self.skipInitialAuditReload = skipInitialAuditReload
        self._auditPagination = State(initialValue: initialAuditPagination)
    }

    private var snapshot: AIControlSnapshot { model.aiState }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                emergencyHeaderPanel
                safetyFloorPanel
                approvalQueuePanel
                policyConfigurationPanel
                liveMonitoringSection
                auditLogPanel
                cliDiagnosticsPanel
            }
            .padding(24)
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
        }
        .onChange(of: snapshot.policy) { _, newPolicy in
            if !draftDirty { draft.load(from: newPolicy) }
        }
    }

    // MARK: 1. 顶部紧急控制条与租约倒计时

    private var emergencyHeaderPanel: some View {
        DSPanel(title: tr("AI 实时控制与紧急停机"),
                subtitle: tr("人工停机、暂停与紧急切断始终高于 AI 指令；重启应用、关窗或切断后权限均归零为 Off。")) {
            VStack(alignment: .leading, spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 10) {
                        headerStatusBadges
                        Spacer(minLength: 8)
                        headerPrimaryButtons
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        headerStatusBadges
                        headerPrimaryButtons
                    }
                }

                if snapshot.idleDowngraded {
                    inlineNotice(
                        symbol: "clock.arrow.circlepath",
                        color: DSTheme.warning,
                        text: tr("长时间无指令已触发空闲自动撤权：配置档位 %@，当前生效档位已降为 %@。需在机器人失能空闲后重新应用策略恢复。",
                                 AIControlStrings.shortLevelName(snapshot.configuredLevel),
                                 AIControlStrings.shortLevelName(snapshot.effectiveLevel))
                    )
                }

                if let cooling = snapshot.breakerCoolingSecondsRemaining, cooling > 0 {
                    inlineNotice(
                        symbol: "flame.fill",
                        color: DSTheme.danger,
                        text: tr("检测到短时重复被拒（重试风暴），熔断冷却中：剩余 %.1f 秒（窗口内拒绝 %d 次）。",
                                 cooling, snapshot.breakerRejectionsInWindow)
                    )
                }

                leaseAndCountdownStrip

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
                        Button(tr("关闭")) { model.clearAILastError() }
                            .buttonStyle(DSActionStyle())
                    }
                    .padding(10)
                    .background(DSTheme.danger.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.danger.opacity(0.35)))
                }
            }
        }
    }

    private var headerStatusBadges: some View {
        HStack(spacing: 8) {
            DSBadge(
                text: AIControlStrings.shortLevelName(snapshot.effectiveLevel),
                color: snapshot.effectiveLevel == .off ? DSTheme.textSecondary : DSTheme.accent,
                symbol: snapshot.effectiveLevel == .off ? "lock.slash" : "shield.lefthalf.filled"
            )
            DSBadge(
                text: snapshot.listening ? tr("IPC 监听中") : tr("IPC 未监听"),
                color: snapshot.listening ? DSTheme.success : DSTheme.textSecondary,
                symbol: snapshot.listening ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
            )
            DSBadge(
                text: tr("会话 %d/4", snapshot.sessions.count),
                color: snapshot.sessions.isEmpty ? DSTheme.textSecondary : DSTheme.accent,
                symbol: "terminal"
            )
            if snapshot.owner != nil {
                DSBadge(text: tr("AI 使能中"), color: DSTheme.warning, symbol: "bolt.fill")
            } else if snapshot.paused && snapshot.configuredLevel != .off {
                DSBadge(text: tr("已暂停"), color: DSTheme.warning, symbol: "pause.circle.fill")
            }
        }
    }

    private var headerPrimaryButtons: some View {
        HStack(spacing: 10) {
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
                .buttonStyle(DSActionStyle(color: DSTheme.warning, prominent: snapshot.configuredLevel != .off))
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
        VStack(alignment: .leading, spacing: 10) {
            if let lease = snapshot.activeLease {
                let renewalMax = max(snapshot.policy.guardrails.leaseIntervalSeconds, 0.05)
                let renewalRem = max(0, snapshot.leaseSecondsRemaining ?? 0)
                let hardMax = max(min(lease.requestedDuration, snapshot.policy.guardrails.maxEnableDurationSeconds), 0.1)
                let hardRem = max(0, snapshot.hardStopSecondsRemaining ?? 0)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Label(tr("活跃使能租约 #%d", Int(lease.id)), systemImage: "timer")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DSTheme.warning)
                        Text(tr("会话：%@ · 模式：%@ · 目标：%@",
                                snapshot.owner ?? "—",
                                AIControlStrings.modeName(raw: lease.mode),
                                lease.target))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(DSTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) {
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
                                tint: DSTheme.accent
                            )
                        }
                        VStack(spacing: 10) {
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
                                tint: DSTheme.accent
                            )
                        }
                    }
                }
                .padding(12)
                .background(DSTheme.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.warning.opacity(0.35)))
            } else {
                HStack(spacing: 16) {
                    if snapshot.configuredLevel > .readOnly, let idleRem = snapshot.idleSecondsRemaining {
                        let idleTotal = max(snapshot.policy.guardrails.idleRevokeSeconds, 1)
                        countdownMeter(
                            title: tr("空闲自动撤权倒计时"),
                            remaining: idleRem,
                            total: idleTotal,
                            tint: DSTheme.accent
                        )
                    } else {
                        Label(tr("当前无活跃使能租约"), systemImage: "timer")
                            .font(.system(size: 12))
                            .foregroundStyle(DSTheme.textSecondary)
                        Spacer(minLength: 0)
                    }
                    if let lastStop = snapshot.lastStop, !lastStop.isEmpty {
                        Text(tr("最近停机：%@", AIControlStrings.stopReasonText(lastStop)))
                            .font(.system(size: 11))
                            .foregroundStyle(DSTheme.textSecondary)
                            .lineLimit(2)
                    }
                }
                .padding(10)
                .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
            }
        }
    }

    private func countdownMeter(title: String, remaining: Double, total: Double, tint: Color) -> some View {
        let ratio = total > 0 ? min(1, max(0, remaining / total)) : 0
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DSTheme.textSecondary)
                Spacer(minLength: 8)
                Text(formatDuration(remaining))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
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

    // MARK: 2. 不可关闭的 4 条物理安全底线

    private var safetyFloorPanel: some View {
        DSPanel(title: tr("物理安全底线（不可关闭）"),
                subtitle: tr("AI 控制与手动驾驶共用同一套 SafetyGate 与控制环；AUTO_SIM 探针豁免不适用于 AI。")) {
            let columns = [
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12),
            ]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                safetyFloorCard(
                    title: tr("全局急停监听"),
                    ok: snapshot.safety.globalStopReady,
                    okText: tr("已就绪"),
                    failText: tr("未就绪（阻止 AI 控制）"),
                    detail: snapshot.safety.globalStopReady
                        ? tr("后台按空格急停 / 回车失能有效。")
                        : tr("须开启输入监控且无安全输入拦截。"),
                    actionTitle: snapshot.safety.globalStopReady ? nil : tr("权限与帮助"),
                    action: openPermissions
                )
                safetyFloorCard(
                    title: tr("UI 看门狗健康"),
                    ok: snapshot.safety.watchdogHealthy,
                    okText: tr("健康"),
                    failText: tr("异常（已冻结使能）"),
                    detail: tr("心跳仅由主界面线程产生，冻结即停机。")
                )
                safetyFloorCard(
                    title: tr("急停锁存状态"),
                    ok: !snapshot.safety.estop && !snapshot.safety.remoteEstop,
                    okText: tr("无急停锁存"),
                    failText: snapshot.safety.estop ? tr("本地急停已锁定") : tr("机器人回传急停"),
                    detail: tr("协议层永久不提供解除急停接口，只能人工复位。")
                )
                safetyFloorCard(
                    title: tr("目标与生命周期监控"),
                    ok: snapshot.safety.loopback && snapshot.safety.monitored,
                    okText: tr("已核验回环 · 监控活跃"),
                    failText: !snapshot.safety.monitored
                        ? tr("生命周期监控未就绪")
                        : tr("未连接 NI 127.0.0.1 仿真器"),
                    detail: tr("当前目标：%@ · 仅限显式 NI 127.0.0.1 回环。",
                               snapshot.target ?? tr("未连接"))
                )
            }
        }
    }

    private func safetyFloorCard(
        title: String,
        ok: Bool,
        okText: String,
        failText: String,
        detail: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(DSTheme.textSecondary)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
            }
            DSBadge(
                text: ok ? okText : failText,
                color: ok ? DSTheme.success : DSTheme.danger,
                symbol: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(DSActionStyle())
                    .padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ok ? DSTheme.line : DSTheme.danger.opacity(0.4)))
        .accessibilityElement(children: .contain)
    }

    // MARK: 3. 人工审批队列（Ask-Before-Act 与逐次使能确认）

    private var approvalQueuePanel: some View {
        DSPanel(title: tr("人工审批队列"),
                subtitle: tr("待批上限 30 秒（单调时钟）；批准后签发仅供原请求消费的 2 秒内存短令牌，不进入 IPC 或审计日志。")) {
            if snapshot.pendingApprovals.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(DSTheme.textSecondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tr("当前没有待审批请求"))
                            .font(.system(size: 13, weight: .medium))
                        Text(tr("在「逐次审批」档位或启用「每次使能前人工确认」时，AI 发起的控制请求会在此停留等待确认。"))
                            .font(.system(size: 11))
                            .foregroundStyle(DSTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
            } else {
                VStack(spacing: 12) {
                    ForEach(snapshot.pendingApprovals) { item in
                        approvalCard(item)
                    }
                }
            }
        }
        .trailingAccessory {
            DSBadge(
                text: tr("%d / %d 待批", snapshot.pendingApprovals.count, AIApprovalQueue.capacity),
                color: snapshot.pendingApprovals.isEmpty ? DSTheme.textSecondary : DSTheme.warning,
                symbol: snapshot.pendingApprovals.isEmpty ? "tray" : "hand.raised.fill"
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

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                DSBadge(text: item.actionTitle, color: DSTheme.warning, symbol: "hand.raised.fill")
                Text(item.method)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                Text(item.summaryLine)
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textPrimary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(String(format: "%.1f s", item.secondsRemaining))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(item.secondsRemaining < 8 ? DSTheme.danger : DSTheme.warning)
            }

            ProgressView(value: ratio)
                .tint(item.secondsRemaining < 8 ? DSTheme.danger : DSTheme.warning)
                .controlSize(.small)
                .accessibilityLabel(tr("审批剩余时间"))
                .accessibilityValue(String(format: "%.1f s", item.secondsRemaining))

            HStack(spacing: 14) {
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
        .padding(14)
        .background(DSTheme.warning.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.warning.opacity(0.45)))
    }

    // MARK: 4. 权限档位与安全护栏配置（严格遵守 ADR-0025 上限）

    private var policyConfigurationPanel: some View {
        let change = draft.changeSummary(against: snapshot.policy, effectiveLevel: snapshot.effectiveLevel)
        let guardrailsEditable = draft.level == .simOnly || draft.level == .askBeforeAct

        return DSPanel(title: tr("权限档位与安全护栏"),
                       subtitle: tr("放宽权限须处于机器人失能空闲状态；收紧权限随时生效并同步失能。修改后需点击「应用策略」提交。")) {
            VStack(alignment: .leading, spacing: 16) {
                // 6 档权限展示：前 4 档可选，后 2 档严格按 ADR-0025 锁定不可启用
                let columns = [GridItem(.adaptive(minimum: 215), spacing: 10)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                    ForEach(AIPermissionLevel.allCases, id: \.self) { level in
                        levelCard(level)
                    }
                }

                Divider()

                // 可勾选护栏与数值护栏
                VStack(alignment: .leading, spacing: 14) {
                    Text(tr("安全护栏参数"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DSTheme.textSecondary)

                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 18) {
                            numericGuardrailsColumn(editable: guardrailsEditable)
                            toggleGuardrailsColumn(editable: guardrailsEditable)
                        }
                        VStack(alignment: .leading, spacing: 16) {
                            numericGuardrailsColumn(editable: guardrailsEditable)
                            toggleGuardrailsColumn(editable: guardrailsEditable)
                        }
                    }

                    // ADR-0025 硬锁定项（只读展示，禁止开放）
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(DSTheme.textSecondary)
                            Text(tr("本阶段已锁定关闭的高危权限（ADR-0025 上限）"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(DSTheme.textSecondary)
                        }
                        HStack(spacing: 10) {
                            lockedGuardrailTag(tr("允许控制真机：锁定关闭"))
                            lockedGuardrailTag(tr("重启机器人程序：锁定关闭"))
                            lockedGuardrailTag(tr("重启 roboRIO：锁定关闭"))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
                }

                if let validation = draftValidationError {
                    inlineNotice(symbol: "exclamationmark.circle.fill", color: DSTheme.danger, text: validation)
                }

                Divider()

                // 提交栏
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        policyCommitStatus(change: change)
                        Spacer(minLength: 8)
                        policyCommitButtons(change: change)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        policyCommitStatus(change: change)
                        policyCommitButtons(change: change)
                    }
                }
            }
        }
    }

    private func levelCard(_ level: AIPermissionLevel) -> some View {
        let locked = !AIPolicyDraft.desktopAllowedLevels.contains(level)
        let selected = draft.level == level
        let activeNow = snapshot.configuredLevel == level

        return Button {
            guard !locked else { return }
            draft.selectLevel(level)
            draftDirty = true
            draftValidationError = nil
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(AIControlStrings.levelTitle(level))
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(DSTheme.textSecondary)
                    } else if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(DSTheme.accent)
                    }
                }
                Text(AIControlStrings.levelSubtitle(level))
                    .font(.system(size: 11))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    if locked {
                        DSBadge(text: tr("暂未开放"), color: DSTheme.textSecondary, symbol: "lock.fill")
                    } else if activeNow {
                        DSBadge(text: tr("当前生效"), color: DSTheme.success, symbol: "checkmark.circle.fill")
                    }
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
            .background(selected && !locked ? DSTheme.accentDim : DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected && !locked ? DSTheme.accent.opacity(0.6) : DSTheme.line)
            )
            .opacity(locked ? 0.55 : 1.0)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .accessibilityLabel(AIControlStrings.levelTitle(level))
        .accessibilityValue(locked ? tr("已锁定，暂未开放") : (selected ? tr("已选择") : tr("未选择")))
        .accessibilityAddTraits(selected && !locked ? .isSelected : [])
    }

    private func numericGuardrailsColumn(editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(tr("单次使能时长上限（秒）"))
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    TextField("0", text: Binding(
                        get: { draft.maxEnableDurationText },
                        set: { draft.maxEnableDurationText = $0; draftDirty = true; draftValidationError = nil }
                    ))
                    .textFieldStyle(DSTextFieldStyle())
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 90)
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
                .textFieldStyle(DSTextFieldStyle())
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 90)
                .disabled(!editable)
                .accessibilityLabel(tr("心跳续约周期（秒）"))
            }

            VStack(alignment: .leading, spacing: 6) {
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
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("空闲自动撤权（秒）"))
                        .font(.system(size: 12, weight: .medium))
                    Text(tr("不可关闭（1–86400 秒，默认 600 秒）"))
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                }
                Spacer()
                TextField("600", text: Binding(
                    get: { draft.idleRevokeText },
                    set: { draft.idleRevokeText = $0; draftDirty = true; draftValidationError = nil }
                ))
                .textFieldStyle(DSTextFieldStyle())
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 90)
                .disabled(draft.level == .off)
                .accessibilityLabel(tr("空闲自动撤权（秒）"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggleGuardrailsColumn(editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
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
                Text(tr("单机练习赛不在当前桌面 AI 控制子集内（ADR-0025）。"))
                    .font(.system(size: 11))
                    .foregroundStyle(DSTheme.textSecondary)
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
                VStack(alignment: .leading, spacing: 5) {
                    Text(tr("NT4 写入主题前缀白名单（留空表示不限主题，逗号或换行分隔）"))
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                    TextField(tr("例如 /Tuning/, /SmartDashboard/"), text: Binding(
                        get: { draft.nt4PrefixesText },
                        set: { draft.nt4PrefixesText = $0; draftDirty = true; draftValidationError = nil }
                    ), axis: .vertical)
                    .textFieldStyle(DSTextFieldStyle())
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(2...4)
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
                Label(tr("待应用改动包含放宽项：须在机器人失能、无练习且无实体手柄活动时提交。"), systemImage: "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else if change.isTightening {
                Label(tr("待应用改动属于收紧权限：可随时生效，若正在使能将立即同步失能。"), systemImage: "shield.checkmark")
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.accentText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(tr("当前策略已生效；修改护栏或档位后点击「应用策略」提交。"))
                .font(.system(size: 12))
                .foregroundStyle(DSTheme.textSecondary)
        }
    }

    private func policyCommitButtons(change: (hasChanges: Bool, requiresIdle: Bool, isTightening: Bool)?) -> some View {
        HStack(spacing: 10) {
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

    // MARK: 5. 实时监控区（会话、虚拟输入三列对照与实体仲裁、NT4 写入追踪）

    private var liveMonitoringSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sessionsAndStatePanel
            virtualInputAndArbitrationPanel
            nt4WritesPanel
        }
    }

    private var sessionsAndStatePanel: some View {
        DSPanel(title: tr("活跃会话与执行状态"),
                subtitle: tr("客户端名称来自本机 IPC 握手，按不可信文本展示。")) {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 18) {
                        keyValueMetric(tr("租约持有人"), snapshot.owner ?? tr("无"))
                        keyValueMetric(tr("应答对端"), snapshot.target ?? tr("未连接"))
                        keyValueMetric(tr("当前控制模式"), snapshot.safety.mode.displayName)
                        keyValueMetric(tr("最近指令"), snapshot.lastCommand ?? tr("无"))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 18) {
                            keyValueMetric(tr("租约持有人"), snapshot.owner ?? tr("无"))
                            keyValueMetric(tr("应答对端"), snapshot.target ?? tr("未连接"))
                        }
                        HStack(spacing: 18) {
                            keyValueMetric(tr("当前控制模式"), snapshot.safety.mode.displayName)
                            keyValueMetric(tr("最近指令"), snapshot.lastCommand ?? tr("无"))
                        }
                    }
                }

                Divider()

                if snapshot.sessions.isEmpty {
                    Text(tr("当前没有已认证的 CLI 会话。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(snapshot.sessions) { session in
                            HStack(spacing: 10) {
                                DSBadge(text: session.id, color: session.id == snapshot.owner ? DSTheme.warning : DSTheme.accent, symbol: "terminal")
                                Text(session.clientName.isEmpty ? tr("未命名客户端") : session.clientName)
                                    .font(.system(size: 12, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if session.truncated {
                                    Text(tr("（已截断，原始 %d 字节）", Int(session.originalByteCount)))
                                        .font(.system(size: 11))
                                        .foregroundStyle(DSTheme.textSecondary)
                                }
                                Spacer(minLength: 0)
                                if session.id == snapshot.owner {
                                    DSBadge(text: tr("当前控车"), color: DSTheme.warning, symbol: "bolt.fill")
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DSTheme.line))
                        }
                    }
                }
            }
        }
    }

    private var virtualInputAndArbitrationPanel: some View {
        DSPanel(title: tr("虚拟输入对照与实体手柄仲裁"),
                subtitle: tr("对比 AI 原始请求值、服务端限幅值与 NI 线缆实际发送值；未观测到发送时明确标示，不代表机器人已确认。")) {
            VStack(alignment: .leading, spacing: 14) {
                // 实体手柄仲裁状态条
                HStack(alignment: .center, spacing: 12) {
                    DSBadge(
                        text: snapshot.arbitration.title,
                        color: arbitrationColor(snapshot.arbitration),
                        symbol: snapshot.arbitration.symbol
                    )
                    Text(snapshot.arbitration.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(arbitrationColor(snapshot.arbitration).opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(arbitrationColor(snapshot.arbitration).opacity(0.3)))

                // 当前生效虚拟槽位
                if !snapshot.activeVirtualSlots.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("当前活跃虚拟槽位（0.5 秒无刷新自动归零）"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DSTheme.textSecondary)
                        ForEach(snapshot.activeVirtualSlots) { slot in
                            HStack(spacing: 12) {
                                Text(tr("槽位 %d", slot.slot))
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                Text(tr("轴：%@", slot.sample.formattedAxes))
                                Text(tr("按键：%@", slot.sample.formattedButtons))
                                Text(tr("POV：%@", slot.sample.formattedPOVs))
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }

                Divider()

                // 最近 32 条虚拟输入历史对照
                if snapshot.inputHistory.isEmpty {
                    Text(tr("尚未记录到 AI 虚拟手柄输入。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(Array(snapshot.inputHistory.reversed())) { entry in
                            inputHistoryRow(entry)
                        }
                    }
                }
            }
        }
    }

    private func inputHistoryRow(_ entry: AIInputHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("#\(entry.id)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
                DSBadge(text: tr("槽位 %d", entry.slot), color: DSTheme.accent, symbol: "gamecontroller")
                Text(tr("会话：%@", entry.session))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DSTheme.textSecondary)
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
                HStack(alignment: .top, spacing: 10) {
                    inputStageBox(title: tr("AI 请求值"), sample: entry.requested, tint: DSTheme.textSecondary)
                    inputStageBox(title: tr("服务端限幅值"), sample: entry.applied, tint: entry.wasClamped ? DSTheme.warning : DSTheme.accent)
                    inputSentStageBox(sample: entry.sent)
                }
                VStack(alignment: .leading, spacing: 8) {
                    inputStageBox(title: tr("AI 请求值"), sample: entry.requested, tint: DSTheme.textSecondary)
                    inputStageBox(title: tr("服务端限幅值"), sample: entry.applied, tint: entry.wasClamped ? DSTheme.warning : DSTheme.accent)
                    inputSentStageBox(sample: entry.sent)
                }
            }
        }
        .padding(10)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
    }

    private func inputStageBox(title: String, sample: AIInputSample, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
            Text(tr("轴：%@", sample.formattedAxes))
            Text(tr("按键：%@ · POV：%@", sample.formattedButtons, sample.formattedPOVs))
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(DSTheme.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(DSTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
    }

    private func inputSentStageBox(sample: AIInputSample?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("实际发送值 (NI 量化)"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(sample != nil ? DSTheme.success : DSTheme.textSecondary)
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
        .padding(8)
        .background(DSTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
    }

    private var nt4WritesPanel: some View {
        DSPanel(title: tr("NT4 调参写入追踪"),
                subtitle: tr("记录最近 32 条经本机回环 NT4 发出的参数写入前后值；主题与取值按不可信文本展示，不保证机器人已采纳。")) {
            if snapshot.ntWrites.isEmpty {
                Text(tr("尚未记录到 AI 的 NT4 写入。"))
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(Array(snapshot.ntWrites.reversed())) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(entry.topic)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                                if entry.topicTruncated {
                                    Text(tr("（主题已截断）"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(DSTheme.textSecondary)
                                }
                                Spacer(minLength: 8)
                                Text(tr("会话：%@", entry.session))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(DSTheme.textSecondary)
                                DSBadge(text: tr("不可信数据"), color: DSTheme.textSecondary, symbol: "exclamationmark.shield")
                            }

                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 10) {
                                    ntValueBox(title: tr("写入前"), value: entry.beforeText ?? tr("未知（null）"), muted: entry.beforeText == nil)
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(DSTheme.textSecondary)
                                    ntValueBox(title: tr("写入后"), value: entry.afterText, muted: false)
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    ntValueBox(title: tr("写入前"), value: entry.beforeText ?? tr("未知（null）"), muted: entry.beforeText == nil)
                                    ntValueBox(title: tr("写入后"), value: entry.afterText, muted: false)
                                }
                            }
                        }
                        .padding(10)
                        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
                    }
                }
            }
        }
    }

    private func ntValueBox(title: String, value: String, muted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DSTheme.textSecondary)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(muted ? DSTheme.textSecondary : DSTheme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
    }

    // MARK: 6. 审计日志分页与 JSONL 导出

    private var auditLogPanel: some View {
        let page = model.aiAuditPage
        let pageNumber = auditPagination.pageNumber

        return DSPanel(title: tr("审计日志"),
                       subtitle: tr("按追加序号倒序分页，不受系统校时影响；导出不含会话凭据，保存位置由系统对话框选定。")) {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        auditControlsLeft(pageNumber: pageNumber)
                        Spacer(minLength: 8)
                        auditControlsRight(page: page)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        auditControlsLeft(pageNumber: pageNumber)
                        auditControlsRight(page: page)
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
                } else if page.records.isEmpty {
                    Text(tr("本页没有审计记录。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                } else {
                    VStack(spacing: 6) {
                        ForEach(page.records) { record in
                            auditRow(record)
                        }
                    }
                }
            }
        }
    }

    private func auditControlsLeft(pageNumber: Int) -> some View {
        HStack(spacing: 10) {
            Text(tr("每页条数"))
                .font(.system(size: 12))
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
            .frame(width: 170)

            Text(tr("第 %d 页", pageNumber))
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DSTheme.textSecondary)
        }
    }

    private func auditControlsRight(page: AIAuditPageResult) -> some View {
        HStack(spacing: 8) {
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
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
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
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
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
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(9)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DSTheme.line))
    }

    private func reloadAuditFromStart() {
        let request = auditPagination.resetToFirstPage()
        model.loadAIAuditPage(before: request.before, limit: request.limit)
    }

    private func exportCurrentAuditPage(page: AIAuditPageResult) {
        switch model.exportDisplayedAIAuditPage(page) {
        case .failure(let error):
            auditPagination.setExportStatus(message: error.message, isError: true)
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

    // MARK: 7. CLI 安装、卸载与健康诊断

    private var cliDiagnosticsPanel: some View {
        let report = model.aiCLIHealth

        return DSPanel(title: tr("CLI 安装与健康诊断"),
                       subtitle: tr("仅在 ~/.local/bin 维护指向随包 MatchSticksDriverStaionCLI 的 msds-ai-cli 符号链接；不提权、不覆盖已有普通文件或外来链接、不改写 shell 配置。")) {
            VStack(alignment: .leading, spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        cliPathStatusCard(report: report)
                        ipcHostHealthCard(report: report)
                    }
                    VStack(alignment: .leading, spacing: 14) {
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

                HStack(spacing: 10) {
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

    private func cliPathStatusCard(report: AICLIHealthReport?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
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
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
    }

    private func ipcHostHealthCard(report: AICLIHealthReport?) -> some View {
        let listening = report?.listening ?? snapshot.listening
        let tokenReady = report?.tokenReady ?? false
        let sessions = report?.authenticatedSessions ?? snapshot.sessions.count

        return VStack(alignment: .leading, spacing: 8) {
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
            Text(tr("本组诊断独立于 CLI 安装状态，不授予任何控制权限。"))
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        .padding(12)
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
                .foregroundStyle(ok ? DSTheme.success : DSTheme.textPrimary)
        }
    }

    // MARK: - 通用视觉辅助

    private func keyValueMetric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inlineNotice(symbol: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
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
