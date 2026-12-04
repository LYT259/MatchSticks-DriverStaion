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
    let model = DSModel(persistenceEnabled: false)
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
    let remote = DSModel(persistenceEnabled: false)
    remote.enableDisableSoundsEnabled = false
    remote.commState = .connected(host: "127.0.0.1")
    remote.robotStatus.estop = true
    check(remote.remoteEstopReported, "safety: remote E-Stop is reported while connected")
    check(!remote.canEnable, "safety: remote E-Stop blocks the model gate")
    remote.setEnabled(true)
    check(!remote.enabled, "safety: direct enable cannot bypass remote E-Stop")
    remote.setEnabled(false)

    let practice = DSModel(persistenceEnabled: false)
    practice.enableDisableSoundsEnabled = false
    practice.soundsEnabled = false
    practice.practiceCountdownSpeech = CountdownSpeechSpy()
    practice.practiceStartDelay = 0
    practice.commState = .connected(host: "127.0.0.1")
    practice.robotStatus.estop = true
    practice.startPractice()
    check(practice.practiceActive, "safety: remote E-Stop practice enters its schedule")
    check(!practice.enabled, "safety: Practice automatic enable honors remote E-Stop")
    practice.aStop()

    let disable = DSModel(persistenceEnabled: false)
    disable.enableDisableSoundsEnabled = false
    disable.commState = .connected(host: "127.0.0.1")
    disable.setEnabled(true)
    disable.pollAndPublishSnapshot()
    check(disable.latestPublishedSnapshotEnabled, "safety: enabled intent reaches the control snapshot")
    disable.setEnabled(false)
    check(!disable.latestPublishedSnapshotEnabled, "safety: manual disable refreshes the snapshot synchronously")

    let modeSwitch = DSModel(persistenceEnabled: false)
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

    let practiceMode = DSModel(persistenceEnabled: false)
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
    let opModeSwitch = DSModel(persistenceEnabled: false)
    opModeSwitch.enableDisableSoundsEnabled = false
    opModeSwitch.commState = .connected(host: "127.0.0.1")
    opModeSwitch.setEnabled(true)
    opModeSwitch.selectOpMode(opMode)
    check(opModeSwitch.selectedOpModeHash == 0, "safety: enabled OpMode change is rejected")
    opModeSwitch.setEnabled(false)

    let practiceOpMode = DSModel(persistenceEnabled: false)
    practiceOpMode.enableDisableSoundsEnabled = false
    practiceOpMode.soundsEnabled = false
    practiceOpMode.practiceCountdownSpeech = CountdownSpeechSpy()
    practiceOpMode.commState = .connected(host: "127.0.0.1")
    practiceOpMode.startPractice()
    practiceOpMode.selectOpMode(opMode)
    check(practiceOpMode.selectedOpModeHash == 0, "safety: Practice OpMode change is rejected")
    practiceOpMode.aStop()

    let feed = SafetyDisconnectFeed()
    let disconnect = DSModel(persistenceEnabled: false)
    disconnect.hidPoller = { feed.devices }
    disconnect.pollAndPublishSnapshot()
    check(disconnect.latestPublishedJoysticks.count == 2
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
    check(disconnect.latestPublishedJoysticks.count == 2
          && disconnect.latestPublishedJoysticks[1].axes == [0.75]
          && disconnect.latestPublishedJoysticks[1].buttons == 0b10
          && disconnect.latestPublishedJoysticks[1].povs == [180],
          "safety: remaining controller keeps its live values and slot")

    feed.devices.removeAll()
    disconnect.pollAndPublishSnapshot()
    check(disconnect.joystickSlots.isEmpty && disconnect.latestPublishedJoysticks.isEmpty,
          "safety: removing all controllers leaves no stale control output")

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
}
