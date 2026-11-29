import AppKit
import SwiftUI
import DSCore

// MARK: 更新角标行为测试（2026-11-23；2026-11-29 按 ADR-0008 改为 ChatGPT Desktop 式）
//
// - 检查更新完全静默：checking 阶段角标不显示、点击忽略；
// - 下载中角标 = 蓝底白字百分比小胶囊（只有百分比，无进度条、无展开 / 收起），点击一律忽略，下载照常推进；
// - 下载就绪后角标 = 蓝色圆形下载图标，点击一下 = 请求安装，沿用 UpdateSafetyGate 点击时刻现场求值；
// - 就绪态锁形按**实时**安全门状态显示（未点击也会显示锁；条件解除后自动变回下载图标）；
// - 渲染：下载中为小胶囊（宽 > 高），就绪为 20pt 圆；
// - 配色 / 动画只复用 DSTheme 与系统默认动画（源码守卫：不出现自造颜色与时长）。

@MainActor
func updateBadgeBehaviorTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // ===== A. 检查静默；下载中点击忽略、下载照常 =====
    let flow = UpdateFlowModel()
    check(!flow.badgeVisible, "badge starts hidden")
    check(flow.badgeTapped() == .ignored, "tap while idle is ignored")
    flow.beganCheck()
    check(!flow.badgeVisible && flow.badgeTapped() == .ignored, "checking is silent: no badge, tap ignored")
    flow.downloadStarted(version: "9.9.9")
    check(flow.badgeVisible, "a new download shows the badge immediately (no click needed)")
    check(flow.badgeTapped() == .ignored, "tap during download is ignored (no expand/collapse)")
    if case .downloading(let progress, let version) = flow.phase {
        check(progress == 0 && version == "9.9.9", "an ignored tap leaves the download state untouched")
    } else {
        check(false, "an ignored tap keeps the downloading phase")
    }
    flow.downloadProgress(0.42)
    check(flow.progressPercent == 42, "progress percent follows the download fraction")
    _ = flow.badgeTapped()
    if case .downloading(let progress, let version) = flow.phase {
        check(abs(progress - 0.42) < 1e-9 && version == "9.9.9", "a tap during download changes neither progress nor version")
    } else {
        check(false, "a tap during download keeps the downloading phase")
    }
    flow.downloadProgress(0.9)
    if case .downloading(let progress, _) = flow.phase {
        check(abs(progress - 0.9) < 1e-9, "the download keeps advancing regardless of taps")
    } else {
        check(false, "download continues regardless of taps")
    }
    check(flow.badgeVisible, "the badge stays visible while downloading")

    // 百分比文本夹在 0–100
    flow.downloadProgress(-0.5)
    check(flow.progressPercent == 0, "negative progress shows 0%")
    flow.downloadProgress(2)
    check(flow.progressPercent == 100, "over-unity progress shows 100%")

    // ===== B. 就绪后点击：请求安装，沿用安全门点击时刻现场求值 =====
    flow.downloadCompleted(version: "9.9.9")
    check(flow.phase == .ready(version: "9.9.9"), "download completion becomes ready")
    var gate = UpdateSafetyGate.State(enabled: true, commConnected: false, estopEngaged: false)
    flow.gateStateProvider = { gate }
    // 实时安全门：未点击就按当前状态显示锁；阻断原因来自 UpdateSafetyGate
    check(flow.gateBlockedNow && flow.gateBlockReasonNow != nil, "ready badge shows the lock while the robot is enabled, without any click")
    check(flow.badgeTapped() == .installRequested && flow.phase == .ready(version: "9.9.9"),
          "tap at 100% requests installation")
    if case .blocked = flow.requestRestart() {} else { check(false, "the install request still passes the live safety gate") }
    check(flow.phase == .ready(version: "9.9.9") && flow.lastBlockReason != nil,
          "a blocked install keeps the downloaded update ready and surfaces the reason")
    gate = UpdateSafetyGate.State(enabled: false, commConnected: false, estopEngaged: false)
    check(!flow.gateBlockedNow, "the lock clears as soon as the gate opens, before any click")
    check(flow.badgeTapped() == .installRequested, "tap after the gate opens requests installation again")
    check(flow.requestRestart() == .initiated && flow.phase == .installing, "an open gate installs the downloaded update")
    check(flow.badgeTapped() == .ignored, "tap while installing is ignored")

    // 实时安全门全分支：通信活跃 / 急停锁存同样显示锁；全部解除则不显示
    let live = UpdateFlowModel()
    live.downloadStarted(version: "2.0")
    live.downloadCompleted(version: "2.0")
    check(!live.gateBlockedNow, "no gate provider means no lock is shown (click still blocks conservatively)")
    var liveGate = UpdateSafetyGate.State(enabled: false, commConnected: true, estopEngaged: false)
    live.gateStateProvider = { liveGate }
    check(live.gateBlockedNow, "active comms show the lock")
    liveGate = UpdateSafetyGate.State(enabled: false, commConnected: false, estopEngaged: true)
    check(live.gateBlockedNow, "a latched E-Stop shows the lock")
    liveGate = UpdateSafetyGate.State(enabled: false, commConnected: false, estopEngaged: false)
    check(!live.gateBlockedNow, "a fully released gate hides the lock")
    if case .initiated = live.requestRestart() {} else { check(false, "sanity: open gate allows restart") }
    check(live.phase == .installing, "sanity: open gate moves to installing")

    // 无 provider 时点击仍保守阻断（与 requestRestart 既有契约一致）
    let unwired = UpdateFlowModel()
    unwired.downloadStarted(version: "3.0")
    unwired.downloadCompleted(version: "3.0")
    check(!unwired.gateBlockedNow && unwired.badgeTapped() == .installRequested, "unwired gate shows the download icon and still requests installation")
    if case .blocked = unwired.requestRestart() {} else { check(false, "unwired gate blocks conservatively on request") }
    check(unwired.phase == .ready(version: "3.0") && unwired.lastBlockReason != nil, "unwired gate keeps the update ready and explains why")

    // 失败 / 无更新 / 新一轮下载清除上次阻断记录
    let again = UpdateFlowModel()
    again.downloadStarted(version: "1")
    again.downloadCompleted(version: "1")
    again.gateStateProvider = { UpdateSafetyGate.State(enabled: true, commConnected: false, estopEngaged: false) }
    _ = again.requestRestart()
    check(again.lastBlockReason != nil, "a blocked request records the reason")
    again.failedQuietly()
    check(again.lastBlockReason == nil && !again.badgeVisible, "a failed download clears the recorded reason and hides the badge")
    let idleFlow = UpdateFlowModel()
    idleFlow.downloadStarted(version: "1")
    idleFlow.updateNotFound()
    check(idleFlow.lastBlockReason == nil && !idleFlow.badgeVisible, "a reset flow clears the state and hides the badge")

    // ===== C. 渲染：下载中 = 小胶囊（宽 > 高，高约 20pt）；就绪 = 20pt 圆 =====
    let rendering = UpdateFlowModel()
    rendering.downloadStarted(version: "9.9.9")
    rendering.downloadProgress(0.4)
    let pill = badgeSize(rendering)
    check(pill.height >= 18 && pill.height <= 24, "the downloading badge is a small pill (≈20pt tall)")
    check(pill.width >= 36 && pill.width <= 72, "the downloading badge only shows the percentage (compact width)")
    check(pill.width / pill.height >= 1.6, "the downloading badge is a pill, not a circle")
    let checkingFlow = UpdateFlowModel()
    checkingFlow.beganCheck()
    let silent = badgeSize(checkingFlow)
    check(silent == .zero, "checking renders nothing")
    rendering.downloadCompleted(version: "9.9.9")
    let ready = badgeSize(rendering)
    check(abs(ready.width - 20) <= 1 && abs(ready.height - 20) <= 1, "the ready badge is a 20pt round install affordance")
    var blockedGate = UpdateSafetyGate.State(enabled: true, commConnected: false, estopEngaged: false)
    rendering.gateStateProvider = { blockedGate }
    let locked = badgeSize(rendering)
    check(locked == ready, "the locked ready badge keeps the same footprint as the download icon")
    blockedGate = UpdateSafetyGate.State(enabled: false, commConnected: false, estopEngaged: false)
    rendering.requestRestart()
    let installing = badgeSize(rendering)
    check(installing == ready, "the installing badge keeps the same footprint")

    // ===== D. 源码守卫：只复用 DSTheme 与系统默认动画；没有进度条 =====
    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let badgeSource = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/Views/UpdateBadge.swift"), encoding: .utf8)) ?? ""
    let englishTable = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
        "Sources/DSCore/Resources/en.lproj/Localizable.strings"), encoding: .utf8)) ?? ""
    check(!badgeSource.isEmpty, "badge source fixture loads")
    check(badgeSource.contains("DSTheme.accent") && badgeSource.contains("DSTheme.textSecondary"),
          "badge colors come from DSTheme")
    check(!badgeSource.contains("Color(red:") && !badgeSource.contains("Color(nsColor:") &&
          !badgeSource.contains("Color(hue:") && !badgeSource.contains(".orange") && !badgeSource.contains(".purple"),
          "badge invents no colors of its own")
    check(!badgeSource.contains("duration:"), "badge uses the system default animation, no invented durations")
    check(!badgeSource.contains("ProgressView(value:"), "the badge shows only the percentage (no progress bar)")
    check(badgeSource.contains("arrow.down.to.line"), "the ready icon is the download glyph (arrow onto a line)")
    check(englishTable.contains("\"正在后台下载新版本 %d%%（自动进行，无需操作）\" = \"Downloading the new version"),
          "the download tooltip has an English translation")
    check(englishTable.contains("\"新版本已下载完成，点击重启安装\" = \"New version downloaded"),
          "the ready tooltip has an English translation")
    check(englishTable.contains("\"重启更新\" = \"Restart to Update\";"),
          "the ready accessibility label keeps its English translation")
}

/// 角标的内在尺寸（无外部 frame）：胶囊与圆形的差异必须来自视图本身。
@MainActor
private func badgeSize(_ flow: UpdateFlowModel) -> CGSize {
    let renderer = ImageRenderer(content: UpdateBadge(flow: flow) {})
    renderer.scale = 1
    return renderer.nsImage?.size ?? .zero
}
