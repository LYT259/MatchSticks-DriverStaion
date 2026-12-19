import AppKit
import DSCore

// MARK: 验收钩子：声音照常播放但音量为 0；测试窗口落内建屏，合盖时落主显示器（2026-11-30 规则）

@MainActor
private func packagedSound(_ name: String) -> NSSound? {
    guard let url = Bundle.module.url(forResource: name, withExtension: "wav") else { return nil }
    return NSSound(contentsOf: url, byReference: false)
}

@MainActor
func audioOutputMuteTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let muted: [String: String] = ["MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO": "1"]

    check(!SoundOutputMute.isMuted(environment: [:]), "默认不静音：正常启动声音照旧")
    check(SoundOutputMute.isMuted(environment: muted), "MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 开启静音")
    check(SoundOutputMute.isMuted(environment: ["GHDS_MUTE_AUDIO": "1"]), "旧前缀别名同样生效")
    check(!SoundOutputMute.isMuted(environment: ["MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO": "0"]), "值为 0 不静音")

    if let plain = packagedSound("Go") {
        SoundOutputMute.apply(to: plain, environment: [:])
        check(plain.volume == 1, "未设钩子：音量保持默认 1.0")
        SoundOutputMute.apply(to: plain, environment: muted)
        check(plain.volume == 0, "设了钩子：音量为 0（文件照常播放，只是听不到）")
    } else {
        check(false, "测试资源里有 Go.wav 可供构造 NSSound")
    }

    // 准备播报：真实 NSSound 经 soundFactory 进入播放路径后音量为 0
    let speech = PracticeCountdownSpeech()
    var spoken: NSSound?
    speech.soundFactory = { _ in
        let sound = packagedSound("Go")
        spoken = sound
        return sound
    }
    speech.muteEnvironment = muted
    speech.speak(.go)
    check(spoken?.volume == 0, "准备播报在静音钩子下以 0 音量播放")
    check(speech.activeSoundName == "Go", "静音不改变播报：当前仍是 Go")
    speech.stop()

    // 阶段音队列：同样以 0 音量播放，队列语义不变
    let player = PracticeAudioPlayer()
    var queued: NSSound?
    player.soundFactory = { _ in
        let sound = packagedSound("Go")
        queued = sound
        return sound
    }
    player.muteEnvironment = muted
    player.enqueue("CHARGE")
    check(queued?.volume == 0, "阶段音在静音钩子下以 0 音量播放")
    check(player.currentName == "CHARGE", "静音不改变队列：当前曲目仍是 CHARGE")
    player.stop()
    check(player.currentName == nil, "stop 后队列清空，与不静音时一致")
}

@MainActor
func windowScreenPolicyTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let builtin: [String: String] = ["MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN": "builtin"]
    let builtinScreen = NSScreen.screens.first { $0.localizedName.contains("Built-in") }
    let externalOnly = NSScreen.screens.filter { !$0.localizedName.contains("Built-in") }

    check(WindowScreenPolicy.targetScreen(environment: [:]) == nil, "未设钩子：不改窗口位置（正常启动零变化）")
    check(WindowScreenPolicy.targetScreen(environment: ["MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN": "primary"]) == nil,
          "未知取值不生效")
    if let builtinScreen {
        check(WindowScreenPolicy.targetScreen(environment: builtin) === builtinScreen, "钩子解析到内建屏")
        check(WindowScreenPolicy.placement(environment: builtin) == .builtIn, "有内建屏时按内建屏放置")
        check(WindowScreenPolicy.targetScreen(environment: ["GHDS_WINDOW_SCREEN": "builtin"]) === builtinScreen,
              "旧前缀别名同样生效")
    } else {
        check(WindowScreenPolicy.placement(environment: builtin, screens: externalOnly) == .primaryWhileClamshell,
              "合盖外接（本机当前没有内建屏）：按主显示器放置")
    }
    // 规则（2026-11-30）：合盖、探测不到内建屏时退到主显示器（列表首项），不再返回 nil。
    if let primary = externalOnly.first {
        check(WindowScreenPolicy.targetScreen(environment: builtin, screens: externalOnly) === primary,
              "钩子开启但没有内建屏（合盖外接）：退到列表首项（主显示器）")
        check(WindowScreenPolicy.placement(environment: builtin, screens: externalOnly) == .primaryWhileClamshell,
              "合盖回退的放置方式标记为主显示器")
        // 只给外接屏时，即使其中一块被命名为别的，也不会被当成内建屏。
        check(WindowScreenPolicy.isBuiltIn(primary) == false, "外接屏不被误判为内建屏")
    }
    check(WindowScreenPolicy.targetScreen(environment: builtin, screens: []) == nil,
          "一块屏幕都没有时才返回 nil")
    check(WindowScreenPolicy.logLine(.builtIn, screen: builtinScreen ?? NSScreen.screens[0],
                                     target: NSRect(x: 1920, y: 108, width: 1180, height: 820))
              .hasPrefix("测试窗口已放到内建屏："),
          "内建屏放置的日志行以「测试窗口已放到内建屏」开头")
    check(WindowScreenPolicy.logLine(.primaryWhileClamshell, screen: NSScreen.screens[0],
                                     target: NSRect(x: 370, y: 130, width: 1180, height: 820))
              .hasPrefix("测试窗口已放到主显示器（合盖外接，未探测到内建屏）："),
          "合盖回退的日志行写明是主显示器、合盖外接")

    // 纯几何：任意窗口尺寸都完整落在 visibleFrame 内并居中
    let visible = NSRect(x: 1920, y: 25, width: 1512, height: 930)
    let fitted = WindowScreenPolicy.centeredFrame(windowSize: NSSize(width: 1180, height: 820), in: visible)
    check(visible.contains(fitted), "主窗默认尺寸整体落在目标屏可见区内")
    check(fitted.midX == visible.midX && fitted.midY == visible.midY, "窗口在目标屏可见区居中")
    check(fitted.size == NSSize(width: 1180, height: 820), "放得下时不改窗口尺寸")
    let oversized = WindowScreenPolicy.centeredFrame(windowSize: NSSize(width: 4000, height: 3000), in: visible)
    check(visible.contains(oversized), "比屏幕还大的窗口被夹到可见区内")
    let negative = NSRect(x: -300, y: -50, width: 320, height: 200)
    check(negative.contains(WindowScreenPolicy.centeredFrame(windowSize: NSSize(width: 200, height: 100), in: negative)),
          "负坐标屏幕同样成立")

    // 真实窗口：内建屏在线就落内建屏；合盖就落主显示器。两种情况下钩子都必须把窗口放好。
    guard let target = WindowScreenPolicy.targetScreen(environment: builtin) else {
        check(false, "钩子开启时总能解析到一块目标屏（内建屏或合盖时的主显示器）")
        return
    }
    let expectedPlacement: WindowScreenPolicy.Placement = builtinScreen == nil ? .primaryWhileClamshell : .builtIn
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: 320),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let origin = window.frame.origin
    let sizeBefore = window.frame.size
    check(WindowScreenPolicy.place(window, environment: [:]) == nil && window.frame.origin == origin,
          "未设钩子：place 为空操作")
    let placed = WindowScreenPolicy.place(window, environment: builtin)
    check(placed != nil && target.visibleFrame.contains(window.frame),
          "设了钩子：离屏窗口被放进目标屏（\(target.localizedName)）可见区")
    check(window.frame.size == sizeBefore, "放置只改位置，不改窗口尺寸（含标题栏的 frame 尺寸前后一致）")
    check(WindowScreenPolicy.placement(environment: builtin) == expectedPlacement,
          "本机当前按\(expectedPlacement == .builtIn ? "内建屏" : "合盖回退（主显示器）")放置")
    check(WindowScreenPolicy.preferredScreen(for: window) === target,
          "Mini 贴底优先同一块目标屏（内建屏，或合盖时的主显示器）")
    window.close()
}

/// 带标题栏的测试宿主即使指定了负坐标，也可能被 AppKit 挪回外接主屏。
/// 首次显示前放到测试屏，后续只核对位置，不能替 Mini 恢复隐藏前的窗口坐标。
@MainActor
final class UITestHostWindow: NSWindow {
    private var prepared = false

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if place != .out && !prepared {
            prepared = true
            animationBehavior = .none
            tabbingMode = .disallowed
            collectionBehavior.insert(.canJoinAllApplications)
            WindowScreenPolicy.place(self)
            verifyPlacement()
            for name in [NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification, NSWindow.didResizeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(checkVisibleFrame(_:)), name: name, object: self)
            }
        }
        super.order(place, relativeTo: otherWin)
        if place != .out { verifyPlacement() }
    }

    @objc private func checkVisibleFrame(_ notification: Notification) {
        if isVisible { verifyPlacement() }
    }

    private func verifyPlacement() {
        guard let target = WindowScreenPolicy.targetScreen(), screen === target, target.frame.contains(frame) else {
            print("FAIL: 测试窗口离开目标屏，窗口 \(windowNumber)，位置 \(frame)")
            orderOut(nil)
            TestSettingsSuite.deleteAll()
            exit(1)
        }
    }
}
