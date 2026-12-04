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
}
