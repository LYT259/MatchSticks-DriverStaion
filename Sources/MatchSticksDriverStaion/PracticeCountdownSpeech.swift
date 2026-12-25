import AppKit
import DSCore

enum PracticeCountdownAudioCatalog {
    static func fileName(for cue: PracticeCountdownCue) -> String {
        switch cue {
        case .driversBehindLine: return "DriversBehindTheLine"
        case .go: return "Go"
        default:
            guard let number = cue.number else { return "" }
            let words = ["", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
            return words[number]
        }
    }
    static func url(for cue: PracticeCountdownCue) -> URL? {
        let name = fileName(for: cue)
        guard !name.isEmpty else { return nil }
        return Bundle.module.url(forResource: name, withExtension: "wav", subdirectory: "Countdown")
            ?? Bundle.module.url(forResource: name, withExtension: "wav")
    }
}

@MainActor
protocol PracticeCountdownSpeaking: AnyObject {
    func speak(_ cue: PracticeCountdownCue)
    func stop()
}

@MainActor
final class PracticeCountdownSpeech: NSObject, NSSoundDelegate, PracticeCountdownSpeaking {
    var playHandler: ((String) -> Void)?
    var stopHandler: (() -> Void)?
    var soundFactory: ((String) -> NSSound?)?
    /// 测试注入：静音钩子的环境字典；nil 时读进程环境。
    var muteEnvironment: [String: String]?
    var diagnosticHandler: (String) -> Void = { NSLog("Practice countdown audio: %@", $0) }
    /// 主线程仅持有当前音效的身份引用供兼容回调比对，不在主线程调用其 play/stop/改 delegate。
    private var currentSound: NSSound?
    private(set) var activeSoundName: String?
    private let worker = SoundPlaybackWorker(label: "matchsticks.driverstaion.countdown-audio")
    private var currentToken: UInt64 = 0

    deinit {
        worker.invalidate()
    }

    func speak(_ cue: PracticeCountdownCue) {
        stop()
        let name = PracticeCountdownAudioCatalog.fileName(for: cue)
        guard !name.isEmpty else { return }
        activeSoundName = name
        if let playHandler {
            playHandler(name)
            return
        }
        let environment = muteEnvironment ?? ProcessInfo.processInfo.environment
        if let soundFactory {
            guard let sound = soundFactory(name) else {
                currentSound = nil
                activeSoundName = nil
                diagnosticHandler("Missing audio file: \(name).wav")
                return
            }
            // 在交出到后台队列前同步应用静音：调用返回瞬间音量为 0，后台 play() 绝不以非零音量进入 CoreAudio
            SoundOutputMute.apply(to: sound, environment: environment)
            currentSound = sound
            let token = worker.advanceToken()
            currentToken = token
            worker.playPrepared(token: token, sound: sound) { [weak self] finishedToken in
                self?.finishPlayback(forToken: finishedToken)
            }
            return
        }
        guard let url = PracticeCountdownAudioCatalog.url(for: cue) else {
            currentSound = nil
            activeSoundName = nil
            diagnosticHandler("Missing audio file: \(name).wav")
            return
        }
        let token = worker.advanceToken()
        currentToken = token
        worker.play(
            token: token,
            url: url,
            muteEnvironment: environment,
            onLoadFailedOnMain: { [weak self] failedToken in
                self?.handleLoadFailed(forToken: failedToken, name: name)
            },
            onFinishOnMain: { [weak self] finishedToken in
                self?.finishPlayback(forToken: finishedToken)
            }
        )
    }

    func stop() {
        guard activeSoundName != nil || currentSound != nil else { return }
        currentSound = nil
        activeSoundName = nil
        let token = worker.advanceToken()
        currentToken = token
        worker.stop(token: token)
        stopHandler?()
    }

    private func finishPlayback(forToken token: UInt64) {
        guard token == currentToken, activeSoundName != nil || currentSound != nil else { return }
        currentSound = nil
        activeSoundName = nil
    }

    private func handleLoadFailed(forToken token: UInt64, name: String) {
        guard token == currentToken, activeSoundName != nil || currentSound != nil else { return }
        currentSound = nil
        activeSoundName = nil
        diagnosticHandler("Missing audio file: \(name).wav")
    }

    func sound(_ sound: NSSound, didFinishPlaying successfully: Bool) {
        guard sound === currentSound else { return }
        currentSound = nil
        activeSoundName = nil
        let token = worker.advanceToken()
        currentToken = token
        worker.stop(token: token)
    }
}
