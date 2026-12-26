import AppKit
import DSCore

private final class SafetyDisconnectFeed {
    var devices = [
        HIDDeviceSnapshot(uniqueID: "safety-a", name: "Safety A", vendorID: 0x1234, productID: 1,
                          axes: [1], axisUsages: [0x30], buttons: 0b11, buttonCount: 4, povs: [90],
                          isXbox: false, mode: .directInput,
                          polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false),
                          usbLocationID: nil),
        HIDDeviceSnapshot(uniqueID: "safety-b", name: "Safety B", vendorID: 0x1234, productID: 2,
                          axes: [0.75], axisUsages: [0x30], buttons: 0b10, buttonCount: 4, povs: [180],
                          isXbox: false, mode: .directInput,
                          polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false),
                          usbLocationID: nil),
    ]
}

private final class SafetyPracticeClock {
    var now: TimeInterval = 1_000
}

private enum SafetyPracticeInterruption: CaseIterable {
    case disable, estop, autoDisable, watchdog
}

@MainActor
private func makeActiveSafetyPractice(clock: SafetyPracticeClock) -> (DSModel, CountdownSpeechSpy) {
    let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    let speech = CountdownSpeechSpy()
    model.enableDisableSoundsEnabled = false
    model.soundsEnabled = false
    model.practiceCountdownSpeech = speech
    model.practiceSeasonYear = 2025
    model.practiceStartDelay = 0
    model.practiceAutoTime = 1
    model.practiceDelayTime = 1
    model.practiceTeleopTime = 15
    model.practiceClock = { clock.now }
    model.commState = .connected(host: "127.0.0.1")
    model.startPractice()
    return (model, speech)
}

@MainActor
func safetyHardeningTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let remote = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    remote.enableDisableSoundsEnabled = false
    remote.commState = .connected(host: "127.0.0.1")
    remote.robotStatus.estop = true
    check(remote.remoteEstopReported, "safety: remote E-Stop is reported while connected")
    check(!remote.canEnable, "safety: remote E-Stop blocks the model gate")
    check(remote.enableExplanation == tx("机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。"),
          "safety: NI remote E-Stop explains restart-code and Reboot recovery")
    remote.setEnabled(true)
    check(!remote.enabled, "safety: direct enable cannot bypass remote E-Stop")
    remote.setEnabled(false)

    let practice = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    practice.enableDisableSoundsEnabled = false
    practice.soundsEnabled = false
    practice.practiceCountdownSpeech = CountdownSpeechSpy()
    practice.practiceStartDelay = 0
    practice.commState = .connected(host: "127.0.0.1")
    practice.robotStatus.estop = true
    practice.startPractice()
    check(!practice.practiceActive && !practice.enabled && !practice.practiceTimerScheduledForTest,
          "safety: remote E-Stop refuses to start Practice instead of running a schedule that can never enable")
    check(practice.dsEvents.last?.text.hasSuffix(tx("拒绝开始练习：%@", tx("机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。"))) == true,
          "safety: the Practice refusal names its real reason in the log")

    let disable = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    disable.enableDisableSoundsEnabled = false
    disable.commState = .connected(host: "127.0.0.1")
    disable.setEnabled(true)
    disable.pollAndPublishSnapshot()
    check(disable.latestPublishedSnapshotEnabled, "safety: enabled intent reaches the control snapshot")
    disable.setEnabled(false)
    check(!disable.latestPublishedSnapshotEnabled, "safety: manual disable refreshes the snapshot synchronously")

    let modeSwitch = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    modeSwitch.enableDisableSoundsEnabled = false
    modeSwitch.commState = .connected(host: "127.0.0.1")
    modeSwitch.setEnabled(true)
    modeSwitch.pollAndPublishSnapshot()
    modeSwitch.setMode(.autonomous)
    check(!modeSwitch.enabled, "safety: operator mode switch disables first")
    check(modeSwitch.mode == .autonomous, "safety: operator mode switch completes after disable")
    check(!modeSwitch.latestPublishedSnapshotEnabled && modeSwitch.latestPublishedSnapshotMode == .autonomous,
          "safety: no enabled autonomous snapshot is published during operator mode switch")
    modeSwitch.setEnabled(true)
    modeSwitch.setMode(.test)
    check(!modeSwitch.enabled && modeSwitch.latestPublishedSnapshotMode == .test
          && !modeSwitch.latestPublishedSnapshotEnabled,
          "safety: Auto to Test also disables before publishing the new mode")
    modeSwitch.setEnabled(true)
    modeSwitch.setMode(.teleoperated)
    check(!modeSwitch.enabled && modeSwitch.latestPublishedSnapshotMode == .teleoperated
          && !modeSwitch.latestPublishedSnapshotEnabled,
          "safety: Test to Teleop also disables before publishing the new mode")

    let practiceMode = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    practiceMode.enableDisableSoundsEnabled = false
    practiceMode.soundsEnabled = false
    practiceMode.practiceCountdownSpeech = CountdownSpeechSpy()
    practiceMode.practiceStartDelay = 0
    practiceMode.commState = .connected(host: "127.0.0.1")
    practiceMode.startPractice()
    practiceMode.setMode(.teleoperated)
    check(practiceMode.practiceActive && practiceMode.mode == .autonomous,
          "safety: operator cannot change mode during Practice")
    practiceMode.aStop()

    let opMode = MRCOpModeInfo(name: "Auto A", group: "Auto", description: "", hash: 0x1234)
    let opModeSwitch = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    opModeSwitch.enableDisableSoundsEnabled = false
    opModeSwitch.commState = .connected(host: "127.0.0.1")
    opModeSwitch.setEnabled(true)
    opModeSwitch.selectOpMode(opMode)
    check(opModeSwitch.selectedOpModeHash == 0, "safety: enabled OpMode change is rejected")
    opModeSwitch.setEnabled(false)

    let practiceOpMode = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    practiceOpMode.enableDisableSoundsEnabled = false
    practiceOpMode.soundsEnabled = false
    practiceOpMode.practiceCountdownSpeech = CountdownSpeechSpy()
    practiceOpMode.commState = .connected(host: "127.0.0.1")
    practiceOpMode.startPractice()
    practiceOpMode.selectOpMode(opMode)
    check(practiceOpMode.selectedOpModeHash == 0, "safety: Practice OpMode change is rejected")
    practiceOpMode.aStop()

    let feed = SafetyDisconnectFeed()
    let disconnect = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    disconnect.hidPoller = { feed.devices }
    disconnect.pollAndPublishSnapshot()
    check(disconnect.latestPublishedJoysticks.count == 6
          && disconnect.latestPublishedJoysticks[0].axes == [1]
          && disconnect.latestPublishedJoysticks[0].buttons == 0b11
          && disconnect.latestPublishedJoysticks[0].povs == [90],
          "safety: disconnect fixture begins at non-neutral full travel")

    feed.devices.removeFirst()
    disconnect.pollAndPublishSnapshot()
    check(disconnect.joystickSlots.map(\.uniqueID) == ["safety-b"],
          "safety: unplugged slot is rebuilt on the first frame")
    check(disconnect.latestPublishedJoysticks.first == JoystickData(),
          "safety: unplugged slot is neutral on the first frame")
    check(disconnect.latestPublishedJoysticks.count == 6
          && disconnect.latestPublishedJoysticks[1].axes == [0.75]
          && disconnect.latestPublishedJoysticks[1].buttons == 0b10
          && disconnect.latestPublishedJoysticks[1].povs == [180],
          "safety: remaining controller keeps its live values and slot")

    feed.devices.removeAll()
    disconnect.pollAndPublishSnapshot()
    check(disconnect.joystickSlots.isEmpty
          && disconnect.latestPublishedJoysticks.count == 6
          && disconnect.latestPublishedJoysticks.allSatisfy { $0 == JoystickData() }
          && disconnect.latestPublishedJoystickDescriptors.count == 6
          && disconnect.latestPublishedJoystickDescriptors.enumerated().allSatisfy {
              $0.element == JoystickSlot.emptyDescriptor(index: $0.offset)
          },
          "safety: removing all controllers leaves six explicitly empty slots, never stale output")

    for interruption in SafetyPracticeInterruption.allCases {
        let clock = SafetyPracticeClock()
        let (model, speech) = makeActiveSafetyPractice(clock: clock)
        check(model.practiceActive && model.enabled && model.practiceTimerScheduledForTest,
              "safety: Practice interruption fixture starts enabled with a live timer")
        switch interruption {
        case .disable:
            model.setEnabled(false)
        case .estop:
            model.triggerEstop()
            model.resetEstop()
        case .autoDisable:
            model.handleClientEventForTest(.autoDisabled(reason: "safety test silence"))
        case .watchdog:
            model.handleClientEventForTest(.watchdogTripped(frozenSeconds: 0.21))
        }
        check(!model.practiceActive && model.practicePhase == .finished,
              "safety: \(interruption) immediately finishes Practice")
        check(!model.practiceTimerScheduledForTest,
              "safety: \(interruption) invalidates the Practice timer")
        check(!model.enabled && !model.latestPublishedSnapshotEnabled,
              "safety: \(interruption) leaves local and published state disabled")
        check(model.latestPublishedMatchTime == nil,
              "safety: \(interruption) removes Practice match time from the final snapshot")
        check(speech.stopCount <= 1,
              "safety: \(interruption) stops countdown speech without duplicate stops")
        clock.now += 5
        model.practiceTick()
        check(!model.enabled && !model.practiceActive,
              "safety: \(interruption) cannot re-enable at a later phase boundary")
        model.aStop()
        model.setEnabled(false)
    }

    let transitionClock = SafetyPracticeClock()
    let (transition, _) = makeActiveSafetyPractice(clock: transitionClock)
    transitionClock.now += 1
    transition.practiceTick()
    check(transition.practiceActive && transition.practicePhase == .delayBeforeTeleop && !transition.enabled,
          "safety: Practice Auto to Delay automatic disable keeps the schedule alive")
    check(transition.practiceTimerScheduledForTest,
          "safety: automatic phase transition keeps the Practice timer scheduled")
    transitionClock.now += 1
    transition.practiceTick()
    check(transition.practiceActive && transition.practicePhase == .teleoperated && transition.enabled,
          "safety: Practice can enable again only on its normal Teleop boundary")
    transition.aStop()

    let lockedSettings = [
        ("teamNumber", "12345"),
        ("manualIP", "127.0.0.2"),
        ("protocolKind", "mrc"),
        ("alliance", "3"),
        ("practiceAutoTime", "20"),
        ("practiceTeleopTime", "140"),
        ("practiceDelayTime", "4"),
    ]
    for lock in ["enabled", "robot", "practice"] {
        let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
        model.enableDisableSoundsEnabled = false
        model.soundsEnabled = false
        model.practiceCountdownSpeech = CountdownSpeechSpy()
        model.commState = .connected(host: "127.0.0.1")
        switch lock {
        case "enabled": model.setEnabled(true)
        case "robot": model.robotStatus.enabled = true
        default:
            model.practiceStartDelay = 5
            model.startPractice()
        }
        let before = model.webSettingsSnapshot()
        for (key, value) in lockedSettings {
            check(model.applyWebSetting(key: key, value: value) != nil,
                  "safety: \(lock) locks WebUI \(key)")
        }
        let after = model.webSettingsSnapshot()
        for (key, _) in lockedSettings {
            check(after[key] == before[key], "safety: rejected \(lock) \(key) keeps its old value")
        }
        model.aStop()
        model.setEnabled(false)
    }

    let operationFeed = SafetyDisconnectFeed()
    let operationLock = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    operationLock.enableDisableSoundsEnabled = false
    operationLock.soundsEnabled = false
    operationLock.practiceCountdownSpeech = CountdownSpeechSpy()
    operationLock.commState = .connected(host: "127.0.0.1")
    operationLock.hidPoller = { operationFeed.devices }
    operationLock.pollAndPublishSnapshot()
    var requestPulses: [RequestWord] = []
    operationLock.requestPulseSenderForTest = { requestPulses.append($0) }
    let enabledOrder = operationLock.joystickSlots.map(\.uniqueID)
    operationLock.setEnabled(true)
    operationLock.setAlliance(.blue1)
    operationLock.moveSlot(from: 0, to: 1)
    operationLock.rebootRoboRIO()
    operationLock.restartRobotCode()
    check(operationLock.alliance == .red1, "safety: enabled alliance change is rejected")
    check(operationLock.joystickSlots.map(\.uniqueID) == enabledOrder,
          "safety: enabled slot reorder is rejected")
    check(requestPulses.isEmpty, "safety: enabled Reboot and Restart Code send no request")

    operationLock.setEnabled(false)
    operationLock.setAlliance(.blue1)
    operationLock.moveSlot(from: 0, to: 1)
    operationLock.rebootRoboRIO()
    operationLock.restartRobotCode()
    check(operationLock.alliance == .blue1 && operationLock.joystickSlots.map(\.uniqueID) != enabledOrder,
          "safety: disabled configuration controls remain usable")
    check(requestPulses.count == 2, "safety: disabled maintenance requests still execute")

    operationLock.startPractice()
    let practiceAlliance = operationLock.alliance
    let practiceOrder = operationLock.joystickSlots.map(\.uniqueID)
    operationLock.setAlliance(.red2)
    operationLock.moveSlot(from: 0, to: 1)
    operationLock.rebootRoboRIO()
    operationLock.restartRobotCode()
    check(operationLock.alliance == practiceAlliance
          && operationLock.joystickSlots.map(\.uniqueID) == practiceOrder,
          "safety: Practice locks alliance and slot ordering")
    check(requestPulses.count == 2, "safety: Practice maintenance commands send no request")
    operationLock.aStop()

    var nt4Starts = 0
    let transport = DSModel(persistenceEnabled: false, transportStartedForTest: true,
                            nt4ServerStartForTest: { nt4Starts += 1 })
    check(!transport.mrcTickHookInstalledForTest, "safety: NI starts without an MRC control hook")
    check(transport.applyWebSetting(key: "protocolKind", value: "mrc") == nil,
          "safety: unlocked runtime protocol switch is accepted")
    check(transport.mrcTickHookInstalledForTest && nt4Starts == 1,
          "safety: runtime NI to MRC starts transport and installs the control hook")
    _ = transport.applyWebSetting(key: "protocolKind", value: "mrc")
    check(nt4Starts == 1, "safety: repeated MRC configuration is idempotent")
    _ = transport.applyWebSetting(key: "protocolKind", value: "ni")
    check(!transport.mrcTickHookInstalledForTest, "safety: switching back to NI clears the MRC hook")
    _ = transport.applyWebSetting(key: "protocolKind", value: "mrc")
    check(transport.mrcTickHookInstalledForTest && nt4Starts == 2,
          "safety: a later MRC switch reinstalls the hook exactly once")

    var raw = DSClient.Snapshot()
    raw.control.enabled = true
    raw.control.estop = true
    raw.control.mode = .autonomous
    raw.matchTime = 12
    raw.joysticks = [JoystickData(axes: [1], buttonCount: 2, buttons: 1, povs: [90])]
    raw.gameData = "A"
    var clipped = raw.control
    clipped.enabled = false
    let expected = ProtobufLite.mrcControlData(
        controlWord: 130,
        matchTimeSec: 12,
        joysticks: raw.joysticks.map {
            ProtobufLite.JoystickWire(buttons: $0.buttons, buttonCount: $0.buttonCount,
                                      axes: $0.axes, povsPacked: DSModel.packPOVs($0.povs))
        },
        currentOpMode: 0,
        gameData: "A"
    )
    check(DSModel.makeMRCControlData(snapshot: raw, control: clipped, opModeHash: 0x1234) == expected,
          "safety: MRC payload uses clipped disable and clears CurrentOpMode")

    let quitClock = SafetyPracticeClock()
    let (quit, _) = makeActiveSafetyPractice(clock: quitClock)
    var quitObservations: [(enabled: Bool, practice: Bool)] = []
    quit.synchronousDisableSenderForTest = {
        quitObservations.append((quit.enabled, quit.practiceActive))
    }
    quit.handleAppWillTerminate()
    check(quitObservations.count == 1 && !quitObservations[0].enabled && !quitObservations[0].practice,
          "safety: app termination sends final disable after disabling and aborting Practice")
    check(!quit.enabled && !quit.practiceActive && !quit.latestPublishedSnapshotEnabled
          && quit.latestPublishedMatchTime == nil,
          "safety: app termination leaves a final disabled non-Practice snapshot")
    quit.handleAppWillTerminate()
    check(quitObservations.count == 1, "safety: repeated termination does not duplicate the active-run disable")

    let sleepClock = SafetyPracticeClock()
    let sleep = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    sleep.enableDisableSoundsEnabled = false
    sleep.soundsEnabled = false
    let sleepSpeech = CountdownSpeechSpy()
    sleep.practiceCountdownSpeech = sleepSpeech
    sleep.practiceStartDelay = 5
    sleep.practiceClock = { sleepClock.now }
    sleep.commState = .connected(host: "127.0.0.1")
    sleep.startPractice()
    check(sleep.practiceActive && !sleep.enabled, "safety: sleep fixture is in disabled Practice delay")
    var sleepDisableCalls = 0
    sleep.synchronousDisableSenderForTest = { sleepDisableCalls += 1 }
    sleep.handleWorkspaceWillSleep()
    check(sleepDisableCalls == 1 && !sleep.practiceActive && !sleep.enabled,
          "safety: sleep aborts even an already-disabled Practice before sending final disable")
    sleep.handleWorkspaceDidWake()
    sleepClock.now += 20
    sleep.practiceTick()
    check(!sleep.enabled && !sleep.practiceActive,
          "safety: wake and later phase boundaries never auto-enable an interrupted Practice")

    let quitEnvironment = ["MATCHSTICKS_DRIVER_STAION_E2E_QUIT_PROBE": "40"]
    check(DSModel.e2eQuitProbeDelay(environment: quitEnvironment, autoSim: true, host: "127.0.0.1") == 40,
          "safety: E2E quit probe accepts only its explicit local simulator configuration")
    check(DSModel.e2eQuitProbeDelay(environment: quitEnvironment, autoSim: false, host: "127.0.0.1") == nil,
          "safety: E2E quit probe is disabled outside AUTO_SIM")
    check(DSModel.e2eQuitProbeDelay(environment: quitEnvironment, autoSim: true, host: "10.0.0.2") == nil,
          "safety: E2E quit probe never targets a robot address")
    check(DSModel.e2eQuitProbeDelay(environment: [:], autoSim: true, host: "127.0.0.1") == nil,
          "safety: E2E quit probe requires an explicit delay")

    // #400：后台防 App Nap 活动断言必须含 userInitiatedAllowingIdleSystemSleep + latencyCritical，且不阻止正常空闲睡眠
    check(DSModel.controlLoopActivityOptions.contains(.userInitiatedAllowingIdleSystemSleep),
          "safety: control loop activity prevents macOS App Nap background priority clamping")
    check(DSModel.controlLoopActivityOptions.contains(.latencyCritical),
          "safety: control loop activity requests latency-critical timer scheduling")
    check(!DSModel.controlLoopActivityOptions.contains(.idleSystemSleepDisabled),
          "safety: control loop activity still allows idle system sleep (sleep handler disarms robot)")

    // #400：HeartbeatBox 使用注入的单调时钟，停顿 >100ms 准确记录并按年龄汇报，不因时钟回拨变负
    var monoNow: TimeInterval = 500
    let hb = HeartbeatBox(clock: { monoNow })
    check(hb.ageSeconds() == 0 && hb.quietState().sinceLastStall == .infinity,
          "safety: fresh HeartbeatBox starts with zero age and no stall")
    monoNow += 0.015
    check(abs(hb.ageSeconds() - 0.015) < 0.0001, "safety: HeartbeatBox age tracks monotonic elapsed time")
    hb.beat()
    check(hb.ageSeconds() == 0 && hb.quietState().sinceLastStall == .infinity,
          "safety: 15ms beat does not flag a UI stall")
    monoNow += 0.150
    hb.beat()
    check(hb.ageSeconds() == 0 && hb.quietState().sinceLastStall == 0,
          "safety: >100ms beat records a UI stall timestamp")
    monoNow += 0.5
    check(abs(hb.quietState().sinceLastStall - 0.5) < 0.0001,
          "safety: sinceLastStall advances monotonically after a stall")
    monoNow -= 2.0
    check(hb.ageSeconds() == 0 && hb.quietState().sinceLastStall == 0,
          "safety: negative clock delta clamps safely to zero")
}
