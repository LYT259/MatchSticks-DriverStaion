import AppKit
import DSCore

// MARK: 验收钩子：声音照常播放但音量为 0；测试窗口只落内建屏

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
    check(WindowScreenPolicy.targetScreen(environment: builtin, screens: externalOnly) == nil,
          "钩子开启但没有内建屏（合盖外接模式）：不猜、返回 nil")
    if let builtinScreen {
        check(WindowScreenPolicy.targetScreen(environment: builtin) === builtinScreen, "钩子解析到内建屏")
        check(WindowScreenPolicy.targetScreen(environment: ["GHDS_WINDOW_SCREEN": "builtin"]) === builtinScreen,
              "旧前缀别名同样生效")
    } else {
        check(false, "本机应有内建屏可供放置窗口（合盖外接模式需在对话里说明）")
    }

    // 纯几何：任意窗口尺寸都完整落在 visibleFrame 内并居中
    let visible = NSRect(x: 1920, y: 25, width: 1512, height: 930)
    let fitted = WindowScreenPolicy.centeredFrame(windowSize: NSSize(width: 1180, height: 820), in: visible)
    check(visible.contains(fitted), "主窗默认尺寸整体落在内建屏可见区内")
    check(fitted.midX == visible.midX && fitted.midY == visible.midY, "窗口在内建屏可见区居中")
    check(fitted.size == NSSize(width: 1180, height: 820), "放得下时不改窗口尺寸")
    let oversized = WindowScreenPolicy.centeredFrame(windowSize: NSSize(width: 4000, height: 3000), in: visible)
    check(visible.contains(oversized), "比屏幕还大的窗口被夹到可见区内")
    let negative = NSRect(x: -300, y: -50, width: 320, height: 200)
    check(negative.contains(WindowScreenPolicy.centeredFrame(windowSize: NSSize(width: 200, height: 100), in: negative)),
          "负坐标屏幕同样成立")

    guard let builtinScreen else { return }
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: 320),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let origin = window.frame.origin
    let sizeBefore = window.frame.size
    check(WindowScreenPolicy.place(window, environment: [:]) == nil && window.frame.origin == origin,
          "未设钩子：place 为空操作")
    let placed = WindowScreenPolicy.place(window, environment: builtin)
    check(placed != nil && builtinScreen.visibleFrame.contains(window.frame), "设了钩子：离屏窗口被放进内建屏可见区")
    check(window.frame.size == sizeBefore, "放置只改位置，不改窗口尺寸（含标题栏的 frame 尺寸前后一致）")
    check(WindowScreenPolicy.preferredScreen(for: window) === builtinScreen, "Mini 贴底优先内建屏")
    window.close()
}
