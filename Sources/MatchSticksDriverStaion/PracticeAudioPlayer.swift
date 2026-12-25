import AppKit

/// 将已准备好的 `NSSound` 单向移交给专用串行音频队列的只读包装盒，避免跨并发域捕获警告。
private struct SoundTransferBox: @unchecked Sendable {
    let sound: NSSound
}

/// 专用串行后台音频执行器：将 `NSSound` 的加载、静音设置、`play()` 与 `stop()` 移出主线程，
/// 避免 macOS CoreAudio HAL 冷初始化或音频设备空闲休眠唤醒同步阻塞主线程 130–230ms，
/// 进而误触发 200ms 安全看门狗（#494）。
///
/// 并发不变量：
/// - 所有底层 `NSSound` 的构造、`play()`、`stop()` 与 `delegate` 变更均在私有串行队列 `queue`
///   上顺序执行，同一时刻至多只有一个活跃音效，绝不跨线程并发访问同一个 `NSSound` 实例；
/// - 主线程每次切曲/停播都会递增受短锁保护的 `latestToken`（O(1) 无阻塞）：后台任务在解码前、
///   播放前与 `play()` 返回后均校验 `token == latestToken`，已过期请求直接跳过或立即停播，
///   既避免多余的 CoreAudio 唤醒，又保证被抢占/停止的旧音效不会延迟响起；
/// - 静音环境快照在主线程同步采集后以值传递进后台，每次 `play()` 之前必定执行
///   `SoundOutputMute.apply(to:environment:)`，严格维持 `MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1`
///   全程 0 音量静音契约。
final class SoundPlaybackWorker: @unchecked Sendable {
    private final class RelayDelegate: NSObject, NSSoundDelegate {
        private let onFinish: () -> Void

        init(onFinish: @escaping () -> Void) {
            self.onFinish = onFinish
            super.init()
        }

        func sound(_ sound: NSSound, didFinishPlaying successfully: Bool) {
            onFinish()
        }
    }

    private let queue: DispatchQueue
    private let tokenLock = NSLock()
    private var latestToken: UInt64 = 0

    // 以下属性仅在 `queue` 上读写
    private var activeSound: NSSound?
    private var activeDelegate: RelayDelegate?
    private var activeToken: UInt64 = 0

    init(label: String = "matchsticks.driverstaion.audio") {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    @discardableResult
    func advanceToken() -> UInt64 {
        tokenLock.lock()
        latestToken &+= 1
        let token = latestToken
        tokenLock.unlock()
        return token
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        tokenLock.lock()
        let match = (latestToken == token)
        tokenLock.unlock()
        return match
    }

    /// 停播旧于 `token` 的活跃音效（主线程无阻塞，不触发完成回调）。
    func stop(token: UInt64) {
        queue.async { [self] in
            guard activeToken < token else { return }
            stopActiveOnQueue()
        }
    }

    /// 宿主销毁时作废一切未执行任务并异步停播释放底层 `NSSound`。
    func invalidate() {
        let token = advanceToken()
        queue.async { [self] in
            guard activeToken < token else { return }
            stopActiveOnQueue()
        }
    }

    /// 在后台串行队列加载并播放包资源音效（生产路径：文件解码与 CoreAudio 唤醒均离主线程）。
    /// `onLoadFailedOnMain` 非空时单独报告 `NSSound` 加载失败（仍受 `token == latestToken` 约束）；
    /// 缺省为 nil 时沿用原有 `onFinishOnMain` 收尾，既有调用方行为不变。
    func play(
        token: UInt64,
        url: URL,
        muteEnvironment: [String: String],
        onLoadFailedOnMain: (@MainActor (UInt64) -> Void)? = nil,
        onFinishOnMain: @escaping @MainActor (UInt64) -> Void
    ) {
        queue.async { [self] in
            guard isCurrent(token) else { return }
            stopActiveOnQueue()
            guard isCurrent(token) else { return }
            guard let sound = NSSound(contentsOf: url, byReference: false) else {
                if let onLoadFailedOnMain {
                    guard isCurrent(token) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { onLoadFailedOnMain(token) }
                    }
                } else {
                    notifyFinishedIfCurrent(token: token, onFinishOnMain: onFinishOnMain)
                }
                return
            }
            SoundOutputMute.apply(to: sound, environment: muteEnvironment)
            startPreparedOnQueue(token: token, sound: sound, onFinishOnMain: onFinishOnMain)
        }
    }

    /// 在后台串行队列播放已构造且已应用静音的 `NSSound`（测试注入 `soundFactory` 路径）。
    func playPrepared(
        token: UInt64,
        sound: NSSound,
        onFinishOnMain: @escaping @MainActor (UInt64) -> Void
    ) {
        let box = SoundTransferBox(sound: sound)
        queue.async { [self] in
            guard isCurrent(token) else { return }
            stopActiveOnQueue()
            guard isCurrent(token) else { return }
            startPreparedOnQueue(token: token, sound: box.sound, onFinishOnMain: onFinishOnMain)
        }
    }

    /// 播放正常结束后释放后台队列上持有的音效引用，避免长驻音频缓冲区。
    func clearFinished(token: UInt64) {
        queue.async { [self] in
            guard activeToken == token else { return }
            activeSound?.delegate = nil
            activeSound = nil
            activeDelegate = nil
        }
    }

    private func startPreparedOnQueue(
        token: UInt64,
        sound: NSSound,
        onFinishOnMain: @escaping @MainActor (UInt64) -> Void
    ) {
        let relay = RelayDelegate { [weak self] in
            self?.clearFinished(token: token)
            if Thread.isMainThread {
                MainActor.assumeIsolated { onFinishOnMain(token) }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { onFinishOnMain(token) }
                }
            }
        }
        sound.delegate = relay
        activeSound = sound
        activeDelegate = relay
        activeToken = token

        let started = sound.play()
        // 若 `sound.play()` 阻塞期间主线程已调用 stop() 或 playImmediately() 抢占，
        // 返回后立刻停播该过期音效，绝不让旧音效继续响起。
        if !isCurrent(token) {
            if activeToken == token {
                stopActiveOnQueue()
            } else {
                sound.delegate = nil
                _ = sound.stop()
            }
            return
        }
        if !started {
            if activeToken == token {
                activeSound?.delegate = nil
                activeSound = nil
                activeDelegate = nil
            }
            notifyFinishedIfCurrent(token: token, onFinishOnMain: onFinishOnMain)
        }
    }

    private func stopActiveOnQueue() {
        activeSound?.delegate = nil
        _ = activeSound?.stop()
        activeSound = nil
        activeDelegate = nil
    }

    private func notifyFinishedIfCurrent(
        token: UInt64,
        onFinishOnMain: @escaping @MainActor (UInt64) -> Void
    ) {
        guard isCurrent(token) else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { onFinishOnMain(token) }
        }
    }
}

@MainActor
final class PracticeAudioPlayer: NSObject, NSSoundDelegate {
    private var queue: [String] = []
    private(set) var currentName: String?
    private var currentSound: NSSound?
    private var currentToken: UInt64 = 0
    private let worker = SoundPlaybackWorker(label: "matchsticks.driverstaion.practice-audio")
    var playHandler: ((String) -> Void)?
    var finishHandler: (() -> Void)?
    /// 测试注入：用真实 NSSound 走播放路径并捕获它；nil 时按包资源加载。
    var soundFactory: ((String) -> NSSound?)?
    /// 测试注入：静音钩子的环境字典；nil 时读进程环境。
    var muteEnvironment: [String: String]?

    deinit {
        worker.invalidate()
    }

    func enqueue(_ filename: String) {
        queue.append(filename)
        startNextIfNeeded()
    }

    /// 抢占播放：停下当前音效、丢弃待播队列，再立即开播（nil 仅停下清空）。
    func playImmediately(_ filename: String?) {
        queue.removeAll()
        currentSound = nil
        currentName = nil
        let token = worker.advanceToken()
        currentToken = token
        worker.stop(token: token)
        if let filename { enqueue(filename) }
    }

    func stop() {
        playImmediately(nil)
    }

    func finishCurrent() {
        let hadRealPlayback = (playHandler == nil && (currentName != nil || currentSound != nil))
        currentSound = nil
        currentName = nil
        if hadRealPlayback {
            let token = worker.advanceToken()
            currentToken = token
            worker.stop(token: token)
        }
        finishHandler?()
        startNextIfNeeded()
    }

    private func finishPlayback(forToken token: UInt64) {
        // 被抢占或已停止的旧音效迟到回调不会推进或误清当前曲目
        guard token == currentToken, currentName != nil else { return }
        currentSound = nil
        currentName = nil
        finishHandler?()
        startNextIfNeeded()
    }

    private func startNextIfNeeded() {
        guard currentName == nil, !queue.isEmpty else { return }
        let filename = queue.removeFirst()
        currentName = filename
        if let playHandler {
            playHandler(filename)
            return
        }
        let environment = muteEnvironment ?? ProcessInfo.processInfo.environment
        if let soundFactory {
            guard let sound = soundFactory(filename) else {
                finishCurrent()
                return
            }
            // 在交出到后台队列前同步应用静音，保证调用返回瞬间音量已为 0 且绝不以非零音量进入 CoreAudio
            SoundOutputMute.apply(to: sound, environment: environment)
            currentSound = sound
            let token = worker.advanceToken()
            currentToken = token
            worker.playPrepared(token: token, sound: sound) { [weak self] finishedToken in
                self?.finishPlayback(forToken: finishedToken)
            }
            return
        }
        guard let url = Bundle.module.url(forResource: filename, withExtension: "wav") else {
            finishCurrent()
            return
        }
        let token = worker.advanceToken()
        currentToken = token
        worker.play(token: token, url: url, muteEnvironment: environment) { [weak self] finishedToken in
            self?.finishPlayback(forToken: finishedToken)
        }
    }

    func sound(_ sound: NSSound, didFinishPlaying successfully: Bool) {
        // 保留 delegate 入口兼容：只由当前音效推进队列
        guard sound === currentSound else { return }
        finishCurrent()
    }
}

enum PracticeSoundEvent {
    case matchStart
    case autoEnd
    case teleopStart
    case allianceShift
    case endgame
    case matchEnd
    case matchStopped
    case timeoutWarning
    case timeoutEnd
}

enum PracticeSoundCatalog {
    static func fileName(for event: PracticeSoundEvent, year: Int) -> String? {
        switch event {
        case .matchStart: return "CHARGE"
        case .autoEnd, .matchEnd: return "ENDMATCH"
        case .teleopStart: return "3BELLS"
        case .allianceShift: return "PowerUp_LinearPop"
        case .matchStopped: return "FOGHORN"
        case .timeoutWarning: return year == 2022 ? "Fanfare" : nil
        case .timeoutEnd: return year == 2022 ? "ENDMATCH" : nil
        case .endgame:
            switch year {
            case 2022, 2023: return "WARNEOM_2022_2023"
            case 2024: return "Guitar"
            case 2025: return "Sonar"
            default: return "WARNEOM_2026"
            }
        }
    }
}
