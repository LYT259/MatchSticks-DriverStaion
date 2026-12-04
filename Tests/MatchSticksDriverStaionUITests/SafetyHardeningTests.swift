import AppKit
import DSCore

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
}
