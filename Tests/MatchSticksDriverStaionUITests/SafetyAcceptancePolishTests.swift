import AppKit
import DSCore

private final class LifecycleUploadTask: DiagnosticsCancelable {
    private(set) var cancelled = false
    func cancel() { cancelled = true }
}

private final class LifecycleDiagnosticsTransport: DiagnosticsTransport {
    private(set) var requests: [URLRequest] = []
    private(set) var tasks: [LifecycleUploadTask] = []

    func send(_ request: URLRequest, body: Data,
              completion: @escaping (Result<Int, Error>) -> Void) -> any DiagnosticsCancelable {
        requests.append(request)
        let task = LifecycleUploadTask()
        tasks.append(task)
        return task
    }
}

@MainActor
func safetyAcceptancePolishTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    @MainActor func makeModel(_ tap: TestStopTap) -> DSModel {
        let model = DSModel(persistenceEnabled: false, globalStopTap: tap)
        model.commState = .connected(host: "192.0.2.2")
        model.hidPoller = { [] }
        model.practiceCountdownSpeech = CountdownSpeechSpy()
        model.practiceAudio.playHandler = { _ in }
        model.practiceAudio.finishHandler = {}
        model.estopSoundPlayer = {}
        return model
    }

    let enableTap = TestStopTap()
    enableTap.secureInputActive = true
    let enableDenied = makeModel(enableTap)
    enableDenied.shortcuts.refresh()
    check(enableDenied.shortcuts.currentEvidence == .secureInput, "polish: Secure Event Input fixture is active")
    enableDenied.setEnabled(true)
    check(enableDenied.dsEvents.last?.text.hasSuffix(tr("拒绝使能：%@", GlobalStopEvidence.secureInputReason)) == true,
          "polish: Enable logs the precise Secure Event Input reason")
    check(enableDenied.dsEvents.last?.text.contains(SafetyGate.globalEstopUnavailableReason) == false,
          "polish: Enable does not misdiagnose Secure Event Input as missing Input Monitoring")

    let practiceTap = TestStopTap()
    practiceTap.secureInputActive = true
    let practiceDenied = makeModel(practiceTap)
    practiceDenied.shortcuts.refresh()
    practiceDenied.startPractice()
    check(!practiceDenied.practiceActive, "polish: Secure Event Input refuses to start Practice")
    check(practiceDenied.dsEvents.last?.text.hasSuffix(tr("拒绝开始练习：%@", GlobalStopEvidence.secureInputReason)) == true,
          "polish: Practice logs the same precise refusal shown in the UI")
    check(practiceDenied.dsEvents.last?.text.contains(SafetyGate.globalEstopUnavailableReason) == false,
          "polish: Practice does not log the generic permission reason")

    let estop = makeModel(TestStopTap())
    estop.soundsEnabled = true
    estop.enableDisableSoundsEnabled = true
    estop.practiceSeasonYear = 2025
    estop.practiceStartDelay = 5
    var estopNow: TimeInterval = 100
    estop.practiceClock = { estopNow }
    var foghorns = 0
    estop.estopSoundPlayer = { foghorns += 1 }
    let speech = CountdownSpeechSpy()
    estop.practiceCountdownSpeech = speech
    estop.startPractice()
    let stopCountBeforeEstop = speech.stopCount
    estop.triggerEstop()
    check(speech.stopCount - stopCountBeforeEstop == 1,
          "polish: Practice E-Stop stops countdown speech exactly once")
    check(estop.latestPublishedSnapshotEstop && !estop.latestPublishedSnapshotEnabled && estop.estopEngaged,
          "polish: E-Stop publishes estop=true enabled=false immediately")
    check(!estop.practiceActive && foghorns == 1, "polish: E-Stop cancels Practice and keeps its own alarm")
    estopNow += 60
    estop.practiceTick()
    check(!estop.enabled && !estop.latestPublishedSnapshotEnabled,
          "polish: a cancelled Practice cannot re-enable at a later phase boundary")

    let enabledMode = makeModel(TestStopTap())
    enabledMode.enableDisableSoundsEnabled = false
    enabledMode.setEnabled(true)
    enabledMode.dsEvents.removeAll()
    enabledMode.setMode(.autonomous)
    check(!enabledMode.enabled && enabledMode.mode == .autonomous, "polish: enabled mode change still disables first")
    check(enabledMode.dsEvents.last?.text.hasSuffix(tr("模式切换：已先失能，再切换为 %@", NIMode.autonomous.displayName)) == true,
          "polish: enabled mode change explains the preceding disable")

    let disabledMode = makeModel(TestStopTap())
    disabledMode.dsEvents.removeAll()
    disabledMode.setMode(.test)
    check(disabledMode.dsEvents.last?.text.hasSuffix(tr("模式切换：%@", NIMode.test.displayName)) == true,
          "polish: an already-disabled mode change uses accurate wording")
    check(disabledMode.dsEvents.contains { $0.text.contains("已先失能") } == false,
          "polish: an already-disabled mode change never claims it disabled first")

    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let modelSource = (try? String(contentsOf: root.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/DSModel.swift"), encoding: .utf8)) ?? ""
    check(modelSource.contains("private(set) var mode: NIMode = .teleoperated"),
          "polish: external mode writes are prevented by the compiler")

    let lifecycleRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-lifecycle-polish-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: lifecycleRoot) }

    func makeLifecycle(_ label: String) -> (DSModel, LifecycleDiagnosticsTransport, CountdownSpeechSpy, () -> [String]) {
        let directory = lifecycleRoot.appendingPathComponent(label, isDirectory: true)
        let outbox = directory.appendingPathComponent("outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        var queue = DiagnosticsQueueState()
        DiagnosticsQueue.add(.init(id: "\(label)-pending", fileName: "\(label)-pending.msdiag", createdAt: Date()),
                             to: &queue, now: Date())
        _ = DiagnosticsQueue.save(queue, to: outbox.appendingPathComponent("queue.json"))
        try? Data("isolated lifecycle fixture".utf8).write(to: outbox.appendingPathComponent("\(label)-pending.msdiag"))

        let model = makeModel(TestStopTap())
        let speech = CountdownSpeechSpy()
        model.practiceCountdownSpeech = speech
        model.practiceSeasonYear = 2025
        model.practiceStartDelay = 0
        var cues: [String] = []
        model.practiceAudio.playHandler = { cues.append($0) }
        model.practiceAudio.finishHandler = {}
        let transport = LifecycleDiagnosticsTransport()
        model.diagnosticsSharing = true
        model.startSessionRecording(directory: directory.appendingPathComponent("sessions", isDirectory: true),
                                    outboxDirectory: outbox, transport: transport,
                                    endpoints: [URL(string: "https://diag.example/v1/sessions")!])
        model.startPractice()
        return (model, transport, speech, { cues })
    }

    let (quit, quitTransport, quitSpeech, quitCues) = makeLifecycle("quit")
    check(quit.practiceActive && quit.enabled && quitTransport.requests.count == 1,
          "polish: quit fixture begins enabled with one paused upload")
    let quitCueCount = quitCues().count
    var quitOrder: [(enabled: Bool, practice: Bool)] = []
    quit.synchronousDisableSenderForTest = { quitOrder.append((quit.enabled, quit.practiceActive)) }
    quit.handleAppWillTerminate()
    check(quitCues().count == quitCueCount, "polish: app quit plays neither a disable nor a Practice-abort cue")
    check(quitSpeech.stopCount == 1 && !quit.practiceActive && !quit.enabled,
          "polish: app quit aborts Practice and disables")
    check(quitOrder.count == 1 && quitOrder.first?.enabled == false && quitOrder.first?.practice == false
          && !quit.latestPublishedSnapshotEnabled && quit.latestPublishedMatchTime == nil,
          "polish: synchronous final disable follows the final non-Practice snapshot")
    check(quitTransport.requests.count == 1 && quitTransport.tasks.first?.cancelled == true,
          "polish: app quit does not resume diagnostics uploads")
    quit.finishSessionRecordingNow()
    let quitFile = (try? FileManager.default.contentsOfDirectory(
        at: lifecycleRoot.appendingPathComponent("quit/sessions", isDirectory: true),
        includingPropertiesForKeys: nil))?.first { $0.pathExtension == SessionLogFormat.fileExtension }
    let quitRows = quitFile.map { SessionLogReader.lines(in: (try? Data(contentsOf: $0)) ?? Data()) } ?? []
    check(quitRows.last?["reason"] as? String == SessionEndReason.appQuit.rawValue,
          "polish: app quit preserves the appQuit recording end reason")

    let (sleep, sleepTransport, sleepSpeech, sleepCues) = makeLifecycle("sleep")
    let sleepCueCount = sleepCues().count
    var sleepOrder: [(enabled: Bool, practice: Bool)] = []
    sleep.synchronousDisableSenderForTest = { sleepOrder.append((sleep.enabled, sleep.practiceActive)) }
    sleep.handleWorkspaceWillSleep()
    check(sleepCues().count == sleepCueCount, "polish: system sleep plays neither a disable nor a Practice-abort cue")
    check(sleepSpeech.stopCount == 1 && !sleep.practiceActive && !sleep.enabled,
          "polish: system sleep aborts Practice and disables")
    check(sleepOrder.count == 1 && sleepOrder.first?.enabled == false && sleepOrder.first?.practice == false
          && !sleep.latestPublishedSnapshotEnabled && sleep.latestPublishedMatchTime == nil,
          "polish: sleep sends its synchronous final disable after the safe snapshot")
    check(sleepTransport.requests.count == 2,
          "polish: non-termination lifecycle disable can resume pending diagnostics")
    sleep.handleWorkspaceDidWake()
}
