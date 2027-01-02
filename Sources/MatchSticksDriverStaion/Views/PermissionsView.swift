import SwiftUI
import AppKit
import CoreGraphics
import DSCore

/// Success requires positive runtime evidence for the specific permission or listener.
enum PermissionTone: Equatable {
    case success, warning, neutral, danger

    var color: Color {
        switch self {
        case .success: return DSTheme.success
        case .warning: return DSTheme.warning
        case .neutral: return DSTheme.textSecondary
        case .danger: return DSTheme.danger
        }
    }
}

// Connection evidence is not the same as a direct permission query.
struct PermissionsView: View {
    let model: DSModel
    @State private var settingsMessage = ""

    private var networkEvidence: LocalNetworkEvidence { model.permissionMonitor.networkEvidence }
    private var firewallEvidence: FirewallEvidence { model.permissionMonitor.firewallEvidence }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                networkPanel
                inputPanel
                firewallPanel
                if !settingsMessage.isEmpty {
                    Label(settingsMessage, systemImage: "info.circle")
                        .font(.callout).foregroundStyle(DSTheme.textSecondary)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(DSTheme.canvas)
        .onAppear { model.shortcuts.refresh() }
    }

    private var networkPanel: some View {
        DSPanel(title: tr("本地网络")) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "network")
                    .font(.system(size: 25, weight: .light)).foregroundStyle(DSTheme.textSecondary)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 8) {
                    DSBadge(text: networkEvidence.badge, color: networkEvidence.tone.color, symbol: networkEvidence.symbol)
                    Text(networkEvidence.explanation(connectionDetail: model.connectionDetail))
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Text(tr("应用无法直接读取本地网络授权状态；未连接也可能由网络、地址或机器人状态引起。"))
                        .font(.caption).foregroundStyle(DSTheme.textSecondary)
                }
                Spacer(minLength: 0)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                instruction(1, tr("打开「系统设置」，进入「隐私与安全性 → 本地网络」。"))
                instruction(2, tr("找到 MatchSticks Driver Station 并开启访问权限。"))
                instruction(3, tr("回到应用，确认 Mac 与机器人位于同一网络，并核对连接设置。"))
            }
            HStack {
                Text(tr("macOS 15 及更新系统提供本地网络权限设置。"))
                    .font(.caption).foregroundStyle(DSTheme.textSecondary)
                Spacer()
                Button(tr("重新检测")) { model.restartPermissionVerification() }
                    .buttonStyle(DSActionStyle())
                // 深链不保证直达本地网络子页面：按钮只承诺打开「隐私与安全性」，提示也只说“已请求”
                Button(tr("打开隐私与安全性")) {
                    openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
                }
                .buttonStyle(DSActionStyle())
            }
        }
    }

    private var inputPanel: some View {
        let evidence = model.shortcuts.currentEvidence
        let tone: PermissionTone = evidence == .ready ? .success : .warning
        let explanation: String = {
            switch evidence {
            case .ready:
                return tr("机器人使能或练习运行时，在其他应用中也可按空格急停、按主键盘或小键盘回车失能。")
            case .permissionRequired:
                return SafetyGate.globalEstopUnavailableReason
            case .secureInput:
                return GlobalStopEvidence.secureInputReason
            case .tapUnavailable:
                return tr("输入监控已授权，但监听器未启动，无法使能机器人。请重新检测，必要时退出并重新打开应用。")
            }
        }()
        return DSPanel(title: tr("键盘快捷键")) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "keyboard")
                    .font(.system(size: 25, weight: .light)).foregroundStyle(DSTheme.textSecondary)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 8) {
                    DSBadge(text: evidence == .ready ? tr("全局急停监听已就绪") : tr("全局急停监听未就绪"),
                            color: tone.color, symbol: evidence == .ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    Text(explanation)
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Text(tr("在「系统设置 → 隐私与安全性 → 输入监控」开启 MatchSticks Driver Station。点「请求输入监控权限」会打开该设置页并自动检测授权结果。若已开启仍未就绪，先选中本应用点「−」移除，再重新添加开启。"))
                        .font(.caption).foregroundStyle(DSTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            Divider()
            HStack {
                Spacer(minLength: 0)
                Button(tr("重新检测")) { model.shortcuts.refresh() }
                Button(tr("打开隐私与安全性")) {
                    openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
                }
                Button(tr("请求输入监控权限")) {
                    model.shortcuts.requestPermissionWithRecovery(requestAccess: { CGRequestListenEventAccess() })
                }
                .disabled(evidence == .ready)
            }
            .buttonStyle(DSActionStyle())
        }
    }

    private var firewallPanel: some View {
        DSPanel(title: tr("防火墙")) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "shield")
                    .font(.system(size: 25, weight: .light)).foregroundStyle(DSTheme.textSecondary)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 8) {
                    DSBadge(text: firewallEvidence.badge,
                            color: firewallEvidence.tone.color,
                            symbol: firewallEvidence.symbol)
                    Text(firewallEvidence.explanation)
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    if case .waiting(let url) = firewallEvidence {
                        Text(tr("在同一网络的另一台设备打开："))
                            .font(.caption).foregroundStyle(DSTheme.textSecondary)
                        Text(url.absoluteString)
                            .font(.system(size: 13, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(tr("验证成功后监听会自动关闭；重新启动应用会重新检测。"))
                            .font(.caption).foregroundStyle(DSTheme.textSecondary)
                    } else if firewallEvidence == .timedOut || firewallEvidence == .failed || firewallEvidence == .unavailable {
                        Text(tr("可点击重新检测再试。"))
                            .font(.caption).foregroundStyle(DSTheme.textSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
            Divider()
            Text(tr("在「系统设置 → 网络 → 防火墙 → 选项」中，检查 MatchSticks Driver Station 是否允许接收传入连接。保留其他应用的防火墙设置即可。"))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(tr("只验证当前地址和端口的 TCP 入站路径。"))
                    .font(.caption).foregroundStyle(DSTheme.textSecondary)
                Spacer()
                Button(tr("重新检测")) { model.restartPermissionVerification() }
                    .buttonStyle(DSActionStyle())
                Button(tr("打开防火墙设置")) {
                    openSettings("x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall")
                }
                .buttonStyle(DSActionStyle())
            }
        }
    }

    private func instruction(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(String(number))
                .font(.caption.weight(.semibold)).foregroundStyle(DSTheme.textSecondary)
                .frame(width: 20, height: 20)
                .background(DSTheme.canvas, in: Circle())
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func openSettings(_ address: String) {
        guard let url = URL(string: address), NSWorkspace.shared.open(url) else {
            settingsMessage = tr("无法直接打开对应页面，请从「系统设置」按上方路径进入。")
            return
        }
        settingsMessage = tr("已请求打开系统设置；若未跳转到对应页面，请按上方路径进入。")
    }
}
