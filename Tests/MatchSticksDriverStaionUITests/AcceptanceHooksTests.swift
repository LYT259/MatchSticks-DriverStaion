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

    audioNonBlockingPlaybackTests(check)
}

private final class ProbeSoundConcurrencyGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var inPlayCount = 0
    private(set) var concurrentPlayDetected = false

    func enterPlay() {
        lock.lock()
        inPlayCount += 1
        if inPlayCount > 1 { concurrentPlayDetected = true }
        lock.unlock()
    }

    func leavePlay() {
        lock.lock()
        inPlayCount = max(0, inPlayCount - 1)
        lock.unlock()
    }
}

private final class ProbeSoundState: @unchecked Sendable {
    private let lock = NSLock()
    private var _playCalls = 0
    private var _stopCalls = 0
    private var _playedOnMainThread: [Bool] = []
    private var _volumesAtPlay: [Float] = []

    var playReturnValue = true
    var autoFinishAfterPlay = false
    var playGate: DispatchSemaphore?
    var playGateTimeout: TimeInterval = 0.35
    var onPlayEntered: (() -> Void)?
    var onStopCalled: (() -> Void)?
    var concurrencyGuard: ProbeSoundConcurrencyGuard?

    func recordPlay(onMain: Bool, volume: Float) {
        lock.lock()
        _playCalls += 1
        _playedOnMainThread.append(onMain)
        _volumesAtPlay.append(volume)
        lock.unlock()
    }

    func recordStop() {
        lock.lock()
        _stopCalls += 1
        lock.unlock()
    }

    var playCalls: Int { lock.lock(); defer { lock.unlock() }; return _playCalls }
    var stopCalls: Int { lock.lock(); defer { lock.unlock() }; return _stopCalls }
    var playedOnMainThread: [Bool] { lock.lock(); defer { lock.unlock() }; return _playedOnMainThread }
    var volumesAtPlay: [Float] { lock.lock(); defer { lock.unlock() }; return _volumesAtPlay }
}

private final class ProbeNSSound: NSSound {
    let probe = ProbeSoundState()

    var playReturnValue: Bool {
        get { probe.playReturnValue }
        set { probe.playReturnValue = newValue }
    }
    var autoFinishAfterPlay: Bool {
        get { probe.autoFinishAfterPlay }
        set { probe.autoFinishAfterPlay = newValue }
    }
    var playGate: DispatchSemaphore? {
        get { probe.playGate }
        set { probe.playGate = newValue }
    }
    var playGateTimeout: TimeInterval {
        get { probe.playGateTimeout }
        set { probe.playGateTimeout = newValue }
    }
    var onPlayEntered: (() -> Void)? {
        get { probe.onPlayEntered }
        set { probe.onPlayEntered = newValue }
    }
    var onStopCalled: (() -> Void)? {
        get { probe.onStopCalled }
        set { probe.onStopCalled = newValue }
    }
    var concurrencyGuard: ProbeSoundConcurrencyGuard? {
        get { probe.concurrencyGuard }
        set { probe.concurrencyGuard = newValue }
    }

    var playCalls: Int { probe.playCalls }
    var stopCalls: Int { probe.stopCalls }
    var playedOnMainThread: [Bool] { probe.playedOnMainThread }
    var volumesAtPlay: [Float] { probe.volumesAtPlay }

    override func play() -> Bool {
        probe.concurrencyGuard?.enterPlay()
        defer { probe.concurrencyGuard?.leavePlay() }
        probe.recordPlay(onMain: Thread.isMainThread, volume: volume)
        probe.onPlayEntered?()
        if let gate = probe.playGate {
            _ = gate.wait(timeout: .now() + probe.playGateTimeout)
        }
        let result = probe.playReturnValue
        if result && probe.autoFinishAfterPlay {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.sound?(self, didFinishPlaying: true)
            }
        }
        return result
    }

    override func stop() -> Bool {
        probe.recordStop()
        probe.onStopCalled?()
        return true
    }

    func fireDidFinishOnMain(successfully: Bool = true) {
        delegate?.sound?(self, didFinishPlaying: successfully)
    }
}

private final class LockedStringList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ value: String) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private func makeProbeSound(_ name: String = "Go") -> ProbeNSSound? {
    guard let url = Bundle.module.url(forResource: name, withExtension: "wav") else { return nil }
    return ProbeNSSound(contentsOf: url, byReference: false)
}

@MainActor
private func waitOnMainRunLoop(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    return condition()
}

@MainActor
func audioNonBlockingPlaybackTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let muted: [String: String] = ["MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO": "1"]

    // 1. #494 核心回归：首次使能时慢 NSSound.play()（模拟 CoreAudio HAL 250–350ms 唤醒）绝不能阻塞主线程
    do {
        let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
        model.commState = .connected(host: "127.0.0.1")
        model.hidPoller = { [] }
        model.enableDisableSoundsEnabled = true
        model.practiceAudio.muteEnvironment = muted

        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        var captured: ProbeNSSound?
        var finished = 0
        model.practiceAudio.finishHandler = { finished += 1 }
        model.practiceAudio.soundFactory = { _ in
            guard let probe = makeProbeSound("Go") else { return nil }
            probe.playGate = gate
            probe.playGateTimeout = 0.35
            probe.autoFinishAfterPlay = true
            probe.onPlayEntered = { entered.signal() }
            captured = probe
            return probe
        }

        let t0 = ProcessInfo.processInfo.systemUptime
        model.setEnabled(true)
        let elapsed = ProcessInfo.processInfo.systemUptime - t0

        check(model.enabled, "#494: 首次使能成功切换为 enabled=true")
        check(elapsed < 0.08, "#494: 慢 NSSound.play() 不阻塞主线程 setEnabled(true)（实测 \(Int(elapsed * 1000))ms）")
        check(model.practiceAudio.currentName == "3BELLS", "#494: Teleop 首次使能同步进入 3BELLS 播放态")
        check(captured?.volume == 0, "#494: 静音钩子在返回前即置音量 0")

        let didEnter = entered.wait(timeout: .now() + 1.0) == .success
        check(didEnter, "#494: 后台音频队列实际触发了 NSSound.play()")
        check(captured?.playedOnMainThread == [false], "#494: NSSound.play() 在非主线程执行，脱离主线程看门狗临界区")
        check(captured?.volumesAtPlay == [0], "#494: 进入 NSSound.play() 时刻音量为 0（全程静音契约）")

        gate.signal()
        let done = waitOnMainRunLoop(timeout: 1.5) { finished == 1 && model.practiceAudio.currentName == nil }
        check(done, "#494: 后台播完后经 didFinishPlaying 正常收尾并清空 currentName")
        model.practiceAudio.stop()
        model.setEnabled(false)
    }

    // 2. 未设静音钩子时不篡改默认音量 1.0（ProbeSound 拦截真实发声，保持测试全程静音）
    do {
        let player = PracticeAudioPlayer()
        player.muteEnvironment = [:]
        let entered = DispatchSemaphore(value: 0)
        var captured: ProbeNSSound?
        player.soundFactory = { _ in
            guard let probe = makeProbeSound("Go") else { return nil }
            probe.autoFinishAfterPlay = true
            probe.onPlayEntered = { entered.signal() }
            captured = probe
            return probe
        }
        player.enqueue("CHARGE")
        check(entered.wait(timeout: .now() + 1.0) == .success, "未静音配置下后台同样触发 play()")
        check(captured?.volume == 1.0 && captured?.volumesAtPlay == [1.0],
              "未设静音钩子时保留 NSSound 默认音量 1.0")
        check(captured?.playedOnMainThread == [false], "未静音配置下也在后台执行 play()")
        _ = waitOnMainRunLoop(timeout: 1.0) { player.currentName == nil }
        player.stop()
    }

    // 3. 后台 play() 阻塞期间调用 stop()：主线程不阻塞、立刻清状态、旧音效返回后立即 stop() 且不触发 finishHandler
    do {
        let player = PracticeAudioPlayer()
        player.muteEnvironment = muted
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        var captured: ProbeNSSound?
        var finishes = 0
        player.finishHandler = { finishes += 1 }
        player.soundFactory = { _ in
            guard let probe = makeProbeSound("Go") else { return nil }
            probe.playGate = gate
            probe.playGateTimeout = 0.35
            probe.onPlayEntered = { entered.signal() }
            probe.onStopCalled = { stopped.signal() }
            captured = probe
            return probe
        }

        player.enqueue("CHARGE")
        check(entered.wait(timeout: .now() + 1.0) == .success, "竞态测试(stop)：后台已进入慢 play()")

        let t0 = ProcessInfo.processInfo.systemUptime
        player.stop()
        let stopElapsed = ProcessInfo.processInfo.systemUptime - t0
        check(stopElapsed < 0.05 && player.currentName == nil,
              "竞态测试(stop)：主线程 stop() 不等待慢 play() 且立即清空状态（\(Int(stopElapsed * 1000))ms）")

        gate.signal()
        check(stopped.wait(timeout: .now() + 1.0) == .success && (captured?.stopCalls ?? 0) >= 1,
              "竞态测试(stop)：慢 play() 返回后立刻在后台停播过期音效")
        _ = waitOnMainRunLoop(timeout: 0.1) { false }
        check(finishes == 0 && player.currentName == nil,
              "竞态测试(stop)：被停止的音效不会触发 finishHandler")
    }

    // 4. 后台 play() 阻塞期间 playImmediately 抢占（A-Stop）：串行不重叠、丢弃待播队列、旧回调不误清
    do {
        let player = PracticeAudioPlayer()
        player.muteEnvironment = muted
        let concurrency = ProbeSoundConcurrencyGuard()
        let gate1 = DispatchSemaphore(value: 0)
        let entered1 = DispatchSemaphore(value: 0)
        let entered2 = DispatchSemaphore(value: 0)
        var createdNames: [String] = []
        var probes: [String: ProbeNSSound] = [:]
        var staleChargeDelegate: (any NSSoundDelegate)?
        let staleDelegateLock = NSLock()
        player.soundFactory = { name in
            createdNames.append(name)
            guard let probe = makeProbeSound("Go") else { return nil }
            probe.concurrencyGuard = concurrency
            if name == "CHARGE" {
                probe.playGate = gate1
                probe.playGateTimeout = 0.35
                probe.onPlayEntered = {
                    staleDelegateLock.lock()
                    staleChargeDelegate = probe.delegate
                    staleDelegateLock.unlock()
                    entered1.signal()
                }
            } else if name == "FOGHORN" {
                probe.onPlayEntered = { entered2.signal() }
            }
            probes[name] = probe
            return probe
        }

        player.enqueue("CHARGE")
        player.enqueue("3BELLS")
        check(entered1.wait(timeout: .now() + 1.0) == .success, "竞态测试(抢占)：首曲 CHARGE 已进入后台慢 play()")

        let t0 = ProcessInfo.processInfo.systemUptime
        player.playImmediately("FOGHORN")
        let preemptElapsed = ProcessInfo.processInfo.systemUptime - t0
        check(preemptElapsed < 0.05 && player.currentName == "FOGHORN",
              "竞态测试(抢占)：playImmediately 不阻塞主线程并立即切换到 FOGHORN")
        check((probes["FOGHORN"]?.playCalls ?? 0) == 0,
              "竞态测试(抢占)：前曲未退出前，新曲在串行队列等待而不并发 play()")

        gate1.signal()
        check(entered2.wait(timeout: .now() + 1.0) == .success,
              "竞态测试(抢占)：前曲释放后 FOGHORN 在后台串行开播")
        check(!concurrency.concurrentPlayDetected, "竞态测试(抢占)：两段 NSSound.play() 严格串行无并发重叠")
        check((probes["CHARGE"]?.stopCalls ?? 0) >= 1, "竞态测试(抢占)：被抢占的前曲已被停播")

        // 模拟旧曲迟到回调（直接经捕获的旧 delegate 派发，绕过 delegate=nil）：token 屏障不得清除 FOGHORN
        staleDelegateLock.lock()
        let capturedStaleDelegate = staleChargeDelegate
        staleDelegateLock.unlock()
        if let chargeProbe = probes["CHARGE"] {
            capturedStaleDelegate?.sound?(chargeProbe, didFinishPlaying: true)
            chargeProbe.fireDidFinishOnMain(successfully: true)
        }
        check(capturedStaleDelegate != nil && player.currentName == "FOGHORN",
              "竞态测试(抢占)：旧曲迟到 didFinishPlaying 不误清 FOGHORN")

        probes["FOGHORN"]?.fireDidFinishOnMain(successfully: true)
        check(player.currentName == nil, "竞态测试(抢占)：FOGHORN 结束后清空当前曲目")
        check(createdNames == ["CHARGE", "FOGHORN"] && probes["3BELLS"] == nil,
              "竞态测试(抢占)：被丢弃的排队曲目 3BELLS 从未构造或播放")
    }

    // 5. 队列积压时连续抢占：已过期的中间任务直接跳过，不白做 play() 唤醒
    do {
        let player = PracticeAudioPlayer()
        player.muteEnvironment = muted
        let gate1 = DispatchSemaphore(value: 0)
        let entered1 = DispatchSemaphore(value: 0)
        let entered3 = DispatchSemaphore(value: 0)
        var probes: [String: ProbeNSSound] = [:]
        player.soundFactory = { name in
            guard let probe = makeProbeSound("Go") else { return nil }
            if name == "CHARGE" {
                probe.playGate = gate1
                probe.playGateTimeout = 0.35
                probe.onPlayEntered = { entered1.signal() }
            } else if name == "FOGHORN" {
                probe.autoFinishAfterPlay = true
                probe.onPlayEntered = { entered3.signal() }
            }
            probes[name] = probe
            return probe
        }

        player.enqueue("CHARGE")
        check(entered1.wait(timeout: .now() + 1.0) == .success, "过期跳过测试：CHARGE 已占住后台队列")
        player.playImmediately("ENDMATCH")
        player.playImmediately("FOGHORN")
        gate1.signal()

        check(entered3.wait(timeout: .now() + 1.0) == .success, "过期跳过测试：最终抢占曲目 FOGHORN 正常播放")
        check((probes["ENDMATCH"]?.playCalls ?? 0) == 0,
              "过期跳过测试：被覆盖的中间曲目 ENDMATCH 跳过 play()，不白唤醒 CoreAudio")
        _ = waitOnMainRunLoop(timeout: 1.0) { player.currentName == nil }
    }

    // 6. play() 返回 false 或资源缺失时自动推进队列，绝不卡死
    do {
        let player = PracticeAudioPlayer()
        player.muteEnvironment = muted
        let playedOrder = LockedStringList()
        player.soundFactory = { name in
            if name == "MISSING" { return nil }
            guard let probe = makeProbeSound("Go") else { return nil }
            if name == "FAIL_PLAY" {
                probe.playReturnValue = false
                probe.onPlayEntered = { playedOrder.append(name) }
            } else {
                probe.autoFinishAfterPlay = true
                probe.onPlayEntered = { playedOrder.append(name) }
            }
            return probe
        }

        player.enqueue("MISSING")
        player.enqueue("FAIL_PLAY")
        player.enqueue("3BELLS")
        let advanced = waitOnMainRunLoop(timeout: 1.5) {
            playedOrder.snapshot().contains("3BELLS")
        }
        check(advanced,
              "故障推进测试：缺失资源与 play() 返回 false 后自动推进到下一首 3BELLS")
        let cleared = waitOnMainRunLoop(timeout: 1.5) {
            player.currentName == nil && playedOrder.snapshot() == ["FAIL_PLAY", "3BELLS"]
        }
        check(cleared && playedOrder.snapshot() == ["FAIL_PLAY", "3BELLS"],
              "故障推进测试：全部完成后队列归空，顺序为 FAIL_PLAY → 3BELLS")
    }

    // 7. 真实打包 wav 端到端异步静音播放（soundFactory == nil，真实 NSSound + MUTE_AUDIO=1）
    do {
        let realPlayer = PracticeAudioPlayer()
        realPlayer.muteEnvironment = muted
        var finishes = 0
        realPlayer.finishHandler = { finishes += 1 }
        let t0 = ProcessInfo.processInfo.systemUptime
        realPlayer.enqueue("Go")
        realPlayer.enqueue("one")
        let enqueueElapsed = ProcessInfo.processInfo.systemUptime - t0
        check(enqueueElapsed < 0.05,
              "真实打包音效：enqueue 两首真实 wav 主线程不阻塞（实测 \(Int(enqueueElapsed * 1000))ms）")
        check(realPlayer.currentName == "Go", "真实打包音效：首曲 Go 立即成为当前曲目")
        let completed = waitOnMainRunLoop(timeout: 4.0) { finishes == 2 && realPlayer.currentName == nil }
        check(completed, "真实打包音效：两首真实 wav 在 0 音量静音下异步顺序播完并触发 didFinishPlaying")
        realPlayer.stop()
    }

    // 8. 急停雾号（真实 NSSound 路径，无注入 estopSoundPlayer）也不在主线程同步阻塞，且全程受 MUTE_AUDIO=1 静音
    do {
        let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
        model.commState = .connected(host: "127.0.0.1")
        model.hidPoller = { [] }
        model.enableDisableSoundsEnabled = true
        let t0 = ProcessInfo.processInfo.systemUptime
        model.triggerEstop()
        let estopElapsed = ProcessInfo.processInfo.systemUptime - t0
        check(model.estopEngaged && estopElapsed < 0.05,
              "急停雾号：triggerEstop() 经后台音频执行器播放，主线程不阻塞（实测 \(Int(estopElapsed * 1000))ms）")
    }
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
