import SwiftUI
import DSCore

// MARK: - 更新流状态机（Sparkle 无关；test-ui.sh 干测试覆盖）
//
// 「ChatGPT 式」UX（报告 §5.5；2026-11-29 修订，ADR-0008）的纯状态侧：
// - 检查更新完全静默（checking 不显示任何 UI）；
// - 发现新版立即后台下载，角标为蓝底白字的百分比小胶囊（无进度条、无展开 / 收起）；
// - 下载就绪后角标收成蓝色下载图标小圆，点击一下 = 请求安装（无第二下确认）：
//   UpdateCenter.requestRestartAndRelaunch 在点击时刻现场求值 UpdateSafetyGate；
//   使能中 / 通信活跃 / 急停锁存时角标直接显示锁——按实时安全门状态，而非上次点击的记录，
//   条件解除后自动变回下载图标。
// - 应用退出时若已就绪：UpdateCenter 走「退出即安装」（见 ADR-0008）。

@MainActor
@Observable
final class UpdateFlowModel {

    enum Phase: Equatable {
        case idle                    // 完全无感（无更新 / 检查完毕）
        case checking                // Sparkle 检查进行中（仅 GitHub 可达后才会进入；UI 不显示）
        case downloading(progress: Double, version: String)
        case ready(version: String)
        case failed                  // 下载失败静默跳过，网络恢复后自动重试
        case installing
    }

    private(set) var phase: Phase = .idle
    /// 最近一次点击被安全门拒绝的原因（tooltip 用）。角标锁形按实时安全门状态显示，不依赖此值。
    private(set) var lastBlockReason: String?

    /// 安全门状态源；nil = 未接入（点击时保守阻断）。生产环境由 UpdateCenter 注入 DSModel。
    var gateStateProvider: (() -> UpdateSafetyGate.State?)?

    enum RestartOutcome: Equatable {
        case initiated
        case blocked(reason: String)
        case notReady
    }

    /// 角标点击的呈现层语义：就绪 = 请求安装（视图转发给 onTap）；其余阶段忽略。
    enum BadgeTap: Equatable {
        case installRequested
        case ignored
    }

    // MARK: 供更新驱动（UpdateCenter）回调喂数据

    func beganCheck() {
        if phase == .idle || phase == .failed { phase = .checking }
    }

    func updateNotFound() {
        if phase != .installing { phase = .idle }
        lastBlockReason = nil
    }

    func downloadStarted(version: String) {
        lastBlockReason = nil
        phase = .downloading(progress: 0, version: version)
    }

    func downloadProgress(_ fraction: Double) {
        guard case .downloading(_, let version) = phase else { return }
        phase = .downloading(progress: min(max(fraction, 0), 1), version: version)
    }

    func downloadCompleted(version: String) {
        if phase != .installing { phase = .ready(version: version) }
    }

    /// 安装阶段（点击放行后 / 安装器接管后）
    func beganInstalling() {
        phase = .installing
    }

    func failedQuietly() {
        if phase != .installing { phase = .failed }
        lastBlockReason = nil
    }

    var badgeVisible: Bool {
        switch phase {
        case .idle, .failed, .checking: return false
        case .downloading, .ready, .installing: return true
        }
    }

    // MARK: 角标呈现

    /// 下载进度百分数（0–100，四舍五入并夹紧）；非下载阶段为 0。
    var progressPercent: Int {
        guard case .downloading(let progress, _) = phase else { return 0 }
        return min(max(Int((progress * 100).rounded()), 0), 100)
    }

    /// 实时安全门（呈现用）：按当前驾驶台状态求值，nil = 当前允许重启。
    /// 未接入门状态源时视为不阻断；点击时 requestRestart 仍按保守规则阻断并给出原因。
    var gateBlockReasonNow: String? {
        guard let state = gateStateProvider?() else { return nil }
        if case .blocked(let reason) = UpdateSafetyGate.evaluate(state) { return reason }
        return nil
    }

    var gateBlockedNow: Bool { gateBlockReasonNow != nil }

    /// 角标点击：就绪时请求安装；下载中 / 检查中 / 安装中 / 空闲一律忽略（下载在后台自动进行）。
    @discardableResult
    func badgeTapped() -> BadgeTap {
        switch phase {
        case .ready: return .installRequested
        case .checking, .downloading, .installing, .idle, .failed: return .ignored
        }
    }

    // MARK: 安装咽喉点

    /// 点击下载图标：唯一放行通道，现场求值安全门
    func requestRestart() -> RestartOutcome {
        guard case .ready = phase else { return .notReady }
        guard let state = gateStateProvider?() else {
            lastBlockReason = tr("驾驶台状态未接入（安全门保守阻断）")
            return .blocked(reason: lastBlockReason!)
        }
        switch UpdateSafetyGate.evaluate(state) {
        case .blocked(let reason):
            lastBlockReason = reason
            return .blocked(reason: reason)
        case .allow:
            lastBlockReason = nil
            phase = .installing
            return .initiated
        }
    }
}
