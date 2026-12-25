import AppKit
import DSCore

// Only the test executable links this backend. It never opens the real tap, posts events,
// or requests system permissions. Changing its switches exercises the production interlock.
@MainActor
final class TestStopTap: GlobalStopTap {
    var permissionGranted = true
    var secureInputActive = false
    var isEnabled: Bool
    var canEnable = true
    private(set) var installs = 0
    private(set) var retries = 0
    private(set) var permissionCacheInvalidations = 0
    private var receive: ((CGEventType, CGEvent) -> Void)?

    init(enabled: Bool = true) { isEnabled = enabled }
    func invalidatePermissionCache() { permissionCacheInvalidations += 1 }
    func install(_ receive: @escaping (CGEventType, CGEvent) -> Void) {
        installs += 1
        self.receive = receive
        isEnabled = permissionGranted && canEnable
    }
    func reenable() {
        retries += 1
        isEnabled = permissionGranted && canEnable
    }
    func invalidate() { isEnabled = false; receive = nil }
    func deliver(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByUserInput || type == .tapDisabledByTimeout { isEnabled = false }
        receive?(type, event)
    }
}

@MainActor
private final class StopDraftTarget: NSObject {
    var submissions = 0
    @objc func submit(_ sender: NSTextField) { submissions += 1 }
}

@MainActor
func globalSafetyShortcutTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let suite = TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.stop-keys")
    defer { TestSettingsSuite.delete(suite.name) }
    func model(_ tap: TestStopTap? = nil) -> DSModel {
        let ds = DSModel(settingsDefaults: suite.defaults, persistenceEnabled: false, globalStopTap: tap ?? TestStopTap())
        ds.commState = .connected(host: "192.0.2.2") // documentation address, inert model without start()
        ds.hidPoller = { [] }
        ds.soundsEnabled = false
        ds.estopSoundPlayer = {}
        ds.practiceAudio.playHandler = { _ in }
        return ds
    }

    for code: UInt16 in [49, 36, 76] {
        for source in [SafetyShortcut.Source.local, .session] {
            let ds = model()
            var alarms = 0
            ds.estopSoundPlayer = { alarms += 1 }
            ds.setEnabled(true)
            ds.pollAndPublishSnapshot()
            check(ds.latestPublishedSnapshotEnabled, "setup publishes an enabled packet")
            var editingEnded = 0
            check(ds.shortcuts.handleSafetyKey(code: code, timestamp: 5, source: source, textFocused: true,
                                               endEditing: { editingEnded += 1 }), "driving handles stop \(code)")
            let other: SafetyShortcut.Source = source == .local ? .session : .local
            check(ds.shortcuts.handleSafetyKey(code: code, timestamp: 5, source: other, textFocused: true,
                                               endEditing: { editingEnded += 1 }), "duplicate local/global delivery")
            check(editingEnded == 1 && !ds.enabled && !ds.latestPublishedSnapshotEnabled,
                  "both delivery orders end editing and clear the outgoing enable bit once")
            check(ds.estopEngaged == (code == 49) && ds.latestPublishedSnapshotEstop == (code == 49),
                  "Space latches E-Stop; either Return only disables")
            check(alarms == (code == 49 ? 1 : 0), "one physical key gives at most one alarm")
            let stopEvents = ds.dsEvents.filter { $0.text.hasSuffix(code == 49 ? tr("E-STOP 触发（Space）") : "] Disabled") }
            check(stopEvents.count == 1, "one physical key writes one stop event")
        }

        let idle = model()
        var idleAlarms = 0
        idle.estopSoundPlayer = { idleAlarms += 1 }
        let before = idle.dsEvents.count
        check(!idle.shortcuts.handleSafetyKey(code: code, timestamp: 11, source: .session) &&
              !idle.shortcuts.handleSafetyKey(code: code, timestamp: 12, source: .local, textFocused: true),
              "idle background key and idle text editor pass through")
        check(!idle.estopEngaged && idleAlarms == 0 && idle.dsEvents.count == before, "idle events have no side effects")

        for source in [SafetyShortcut.Source.session, .local] {
            let practice = model()
            var now: TimeInterval = 100
            practice.practiceClock = { now }
            practice.practiceStartDelay = 5
            practice.startPractice()
            check(practice.practiceActive && !practice.enabled, "Practice begins in a disabled countdown")
            check(practice.shortcuts.handleSafetyKey(code: code, timestamp: 2, source: source, textFocused: true),
                  "countdown accepts \(code) from either source")
            now += 30
            practice.practiceTick()
            check(!practice.practiceActive && !practice.enabled && practice.estopEngaged == (code == 49),
                  "timer cannot re-enable after the countdown is stopped")
        }
    }

    // Use AppKit's window, field editor and modifier flags. No key is posted to the system.
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 250, height: 80),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let field = NSTextField(frame: NSRect(x: 10, y: 12, width: 170, height: 26))
    let draftTarget = StopDraftTarget()
    field.target = draftTarget
    field.action = #selector(StopDraftTarget.submit(_:))
    field.cell?.sendsActionOnEndEditing = true
    window.contentView?.addSubview(field)
    defer { window.close() }
    let modifiers: [NSEvent.ModifierFlags] = [[], .shift, .capsLock, [.shift, .capsLock], .command, .control, .option,
                                               [.command, .option, .control]]
    for code: UInt16 in [49, 36, 76] {
        for flags in modifiers {
            let ds = model()
            ds.setEnabled(true)
            field.stringValue = "10.12.34.2"
            window.makeFirstResponder(field)
            field.selectText(nil)
            (field.currentEditor() as? NSTextView)?.string = "10.12."
            let submissionsBeforeStop = draftTarget.submissions
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 7, windowNumber: window.windowNumber, context: nil,
                characters: code == 49 ? " " : "\r", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) else {
                check(false, "AppKit key fixture"); continue
            }
            check(field.currentEditor() != nil, "test owns the field editor")
            if flags.contains(.command), let sessionCopy = key.cgEvent {
                ds.shortcuts.handleSafetyKey(code: code, timestamp: sessionCopy.timestamp, source: .session)
            }
            check(ds.shortcuts.localKeyDown(key, in: window) == nil && field.currentEditor() == nil &&
                  draftTarget.submissions == submissionsBeforeStop && ds.manualIP.isEmpty, "stop dismisses the editor and swallows \(code)/\(flags.rawValue)")
            check(!ds.enabled && ds.estopEngaged == (code == 49), "modifiers do not mask an active safety key")
            field.selectText(nil)
            let idle = model()
            check(idle.shortcuts.localKeyDown(key, in: window) === key && field.currentEditor() != nil,
                  "idle field keeps the exact key for normal editing/submission")
            if !flags.intersection([.command, .control, .option]).isEmpty {
                check(SafetyShortcut.action(code: code, source: .local, enabled: false, practice: false,
                      autonomous: false, textFocused: false, commandModified: true) == nil,
                      "idle system chords are available outside text editing")
            }
        }
    }

    guard let physicalKey = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true) else {
        check(false, "Quartz key fixture"); return
    }
    physicalKey.flags = [.maskShift, .maskCommand, .maskAlternate, .maskControl, .maskAlphaShift]
    for code: UInt16 in [49, 36, 76] {
        let tap = TestStopTap(enabled: false)
        let ds = model(tap)
        ds.shortcuts.refresh()
        ds.setEnabled(true)
        physicalKey.setIntegerValueField(.keyboardEventKeycode, value: Int64(code))
        tap.deliver(.keyDown, physicalKey)
        check(!ds.enabled && ds.estopEngaged == (code == 49), "global callback handles modified key \(code)")
    }

    for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
        let tap = TestStopTap(enabled: false)
        let ds = model(tap)
        check(!ds.canEnable && !ds.globalEstopReady, "permission alone never authorizes enable")
        tap.canEnable = false
        ds.shortcuts.refresh()
        check(ds.shortcuts.currentEvidence == .tapUnavailable && !ds.canEnable, "failed creation is never ready")
        tap.canEnable = true
        ds.shortcuts.refresh()
        ds.setEnabled(true)
        ds.pollAndPublishSnapshot()
        tap.deliver(type, physicalKey)
        check(tap.retries == 1 && ds.globalEstopReady && ds.enabled, "successful immediate recovery keeps the session running")
        if type == .tapDisabledByUserInput { tap.permissionGranted = false } else { tap.canEnable = false }
        tap.deliver(type, physicalKey)
        let expected: GlobalStopEvidence = tap.permissionGranted ? .tapUnavailable : .permissionRequired
        check(tap.retries == 2 && ds.shortcuts.currentEvidence == expected && !ds.globalEstopReady &&
              !ds.enabled && !ds.latestPublishedSnapshotEnabled && !ds.canEnable,
              "failure of \(type) immediately disables the wire and blocks re-enable")
        let failureMessage = tr("全局急停监听失效：已强制失能并中止练习。请在「权限与帮助」重新检测。")
        check(ds.dsEvents.filter { $0.text.hasSuffix(failureMessage) }.count == 1, "tap failure leaves one diagnostic")
        ds.setEnabled(true)
        check(!ds.enabled, "ordinary operator request remains blocked after loss")
        tap.canEnable = true
        tap.permissionGranted = true
        ds.shortcuts.refresh()
        check(ds.globalEstopReady && !ds.enabled, "successful recheck never auto-enables")
    }

    let returningTap = TestStopTap(enabled: false)
    returningTap.permissionGranted = false
    let returning = model(returningTap)
    returning.shortcuts.install()
    check(returningTap.installs == 0 && !returning.globalEstopReady, "startup with denied permission never creates a tap")
    returningTap.permissionGranted = true
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApplication.shared)
    check(returningTap.installs == 1 && returning.globalEstopReady && !returning.enabled,
          "returning to the app installs a newly authorized tap without enabling")
    returning.setEnabled(true)
    returningTap.permissionGranted = false
    check(!returning.globalEstopReady, "live permission loss invalidates readiness before the next UI refresh")
    returning.shortcuts.checkWhileDriving()
    check(!returning.enabled && !returning.canEnable, "periodic health check catches a silent revocation")
    returning.shortcuts.uninstall()

    let secureTap = TestStopTap()
    let secure = model(secureTap)
    secure.setEnabled(true)
    secure.pollAndPublishSnapshot()
    secureTap.secureInputActive = true
    check(!secure.globalEstopReady && secure.shortcuts.currentEvidence == .secureInput,
          "a still-enabled port cannot prove delivery during Secure Event Input")
    secure.pollAndPublishSnapshot()
    check(!secure.enabled && !secure.latestPublishedSnapshotEnabled && !secure.canEnable,
          "the next control snapshot disarms on secure input without waiting for a tap notification")
    secureTap.secureInputActive = false
    secure.shortcuts.refresh()
    check(secure.canEnable && !secure.enabled, "ending secure input and rechecking never enables outputs")

    let tap = TestStopTap(enabled: false)
    let practice = model(tap)
    practice.shortcuts.refresh()
    practice.practiceStartDelay = 5
    practice.startPractice()
    tap.canEnable = false
    tap.deliver(.tapDisabledByTimeout, physicalKey)
    practice.practiceTick()
    check(!practice.practiceActive && !practice.enabled && !practice.globalEstopReady, "tap loss cancels disabled Practice")
    practice.startPractice()
    check(!practice.practiceActive, "a new practice also requires a functioning global stop")
    let manualAuto = model()
    manualAuto.setMode(.autonomous)
    manualAuto.setEnabled(true)
    check(manualAuto.shortcuts.handleSafetyKey(code: 51, timestamp: 7, source: .session) && !manualAuto.enabled &&
          !manualAuto.estopEngaged, "Backspace stops standalone Autonomous without latching E-Stop")
    manualAuto.setMode(.teleoperated)
    manualAuto.setEnabled(true)
    check(!manualAuto.shortcuts.handleSafetyKey(code: 51, timestamp: 8, source: .session) && manualAuto.enabled,
          "Backspace leaves Teleop running")
    manualAuto.setEnabled(false)

    for host in ["127.0.0.1", "127.255.255.254", "::1", "localhost"] {
        let link = DSClient.CommState.connected(host: host)
        check(DSModel.isAutoSimLoopbackDestination(autoSim: true, configuredHost: host, link: link), "loopback \(host)")
        check(!DSModel.isAutoSimLoopbackDestination(autoSim: false, configuredHost: host, link: link), "ordinary session \(host)")
        for other in ["", "192.0.2.2", "127.1.example", "127.0.0.1\0.example", "localhost.example", "128.0.0.1"] {
            check(!DSModel.isAutoSimLoopbackDestination(autoSim: true, configuredHost: other, link: link) &&
                  !DSModel.isAutoSimLoopbackDestination(autoSim: true, configuredHost: host, link: .connected(host: other)),
                  "neither an unpinned target nor a non-loopback peer inherits the bypass")
        }
    }
    let missing = TestStopTap(enabled: false)
    missing.permissionGranted = false
    let ordinary = model(missing)
    ordinary.manualIP = "127.0.0.1"
    ordinary.commState = .connected(host: "127.0.0.1")
    if !DSModel.isAutoSim {
        ordinary.setEnabled(true)
        check(!ordinary.enabled && !ordinary.globalEstopReady, "manual loopback still needs a real tap")
        check(ordinary.globalStopExplanation == SafetyGate.globalEstopUnavailableReason,
              "Practice sees the global-stop refusal even when Enable would report a different prerequisite")
        let readyForEnable = model()
        check(readyForEnable.enableActionExplanation == tr("使能机器人（需已连接且无急停）"),
              "an actionable Enable keeps the original tooltip while denied states show the real reason")
    }

    // TCC 预检短缓存（#494）：TTL 内多次读只打一次 tccd 查询；过期、invalidate、时钟倒退都重查
    do {
        var fakeClock: TimeInterval = 100
        var granted = true
        var queryCount = 0
        let cache = ListenAccessPreflightCache(ttl: 0.2, now: { fakeClock }, query: {
            queryCount += 1
            return granted
        })
        check(cache.value() && queryCount == 1, "preflight cache queries system once on first read")
        var allCachedTrue = true
        for _ in 0..<50 { if !cache.value() { allCachedTrue = false } }
        check(allCachedTrue && queryCount == 1, "50 reads within TTL issue only one TCC query")
        granted = false
        check(cache.value() && queryCount == 1, "cached grant is returned inside TTL")
        fakeClock += 0.21
        check(!cache.value() && queryCount == 2, "after TTL expiry cache re-queries and observes revocation")
        fakeClock += 0.05
        cache.invalidate()
        granted = true
        check(cache.value() && queryCount == 3, "explicit invalidation forces fresh query inside TTL")
        fakeClock -= 1.0
        check(cache.value() && queryCount == 4, "clock jumping backwards cannot pin a stale cached value")
    }

    do {
        let alreadyTap = TestStopTap(enabled: false)
        let already = model(alreadyTap)
        var alreadyReqCalls = 0
        var alreadyOpenCalls = 0
        already.shortcuts.openListenSettings = { alreadyOpenCalls += 1 }
        already.shortcuts.requestPermissionWithRecovery(requestAccess: { alreadyReqCalls += 1; return true })
        check(alreadyReqCalls == 0 && alreadyOpenCalls == 0 && already.globalEstopReady &&
              alreadyTap.installs == 1 && !already.enabled,
              "granted permission recovers the tap without re-requesting or opening settings or enabling")
        already.shortcuts.stopPermissionPolling()

        let nativeTap = TestStopTap(enabled: false)
        nativeTap.permissionGranted = false
        let native = model(nativeTap)
        var nativeReqCalls = 0
        var nativeOpenCalls = 0
        native.shortcuts.openListenSettings = { nativeOpenCalls += 1 }
        native.shortcuts.requestPermissionWithRecovery(requestAccess: {
            nativeReqCalls += 1
            nativeTap.permissionGranted = true
            return true
        })
        check(nativeReqCalls == 1 && nativeOpenCalls == 0 && native.globalEstopReady &&
              native.canEnable && !native.enabled,
              "native prompt grant recovers readiness without opening settings or auto-enabling")
        native.shortcuts.stopPermissionPolling()

        let sysTap = TestStopTap(enabled: false)
        sysTap.permissionGranted = false
        let sys = model(sysTap)
        var sysReqCalls = 0
        var sysOpenCalls = 0
        var fakeNow = Date(timeIntervalSince1970: 1_700_000_000)
        sys.shortcuts.openListenSettings = { sysOpenCalls += 1 }
        sys.shortcuts.now = { fakeNow }
        sys.shortcuts.requestPermissionWithRecovery(requestAccess: { sysReqCalls += 1; return false })
        check(sysReqCalls == 1 && sysOpenCalls == 1 && sys.shortcuts.hasActivePermissionPoll &&
              !sys.globalEstopReady && !sys.canEnable,
              "non-prompting permission request opens settings once and starts a bounded poll without enabling")
        sys.shortcuts.pollPermissionRecoveryTick()
        check(sysReqCalls == 1 && !sys.globalEstopReady && sys.shortcuts.hasActivePermissionPoll,
              "polling only preflights and never re-fires CGRequestListenEventAccess while user grants in Settings")
        sysTap.permissionGranted = true
        sys.shortcuts.pollPermissionRecoveryTick()
        check(sys.globalEstopReady && !sys.shortcuts.hasActivePermissionPoll && sysTap.installs == 1 &&
              !sys.enabled && sys.canEnable,
              "granting in System Settings is picked up automatically and installs tap without auto-enable")
        sys.shortcuts.stopPermissionPolling()

        let timeoutTap = TestStopTap(enabled: false)
        timeoutTap.permissionGranted = false
        let timed = model(timeoutTap)
        var timeoutReqCalls = 0
        timed.shortcuts.openListenSettings = {}
        timed.shortcuts.now = { fakeNow }
        timed.shortcuts.requestPermissionWithRecovery(requestAccess: { timeoutReqCalls += 1; return false })
        fakeNow = fakeNow.addingTimeInterval(300)
        timed.shortcuts.pollPermissionRecoveryTick()
        check(!timed.shortcuts.hasActivePermissionPoll && !timed.globalEstopReady && timeoutReqCalls == 1,
              "permission poll stops after its deadline and stays fail-closed")
        timed.shortcuts.stopPermissionPolling()

        let inactiveTap = TestStopTap(enabled: false)
        inactiveTap.canEnable = false
        let inactive = model(inactiveTap)
        inactive.shortcuts.refresh()
        check(inactive.shortcuts.currentEvidence == .tapUnavailable &&
              inactive.globalStopExplanation ==
                  tr("输入监控已授权，但监听器未启动，无法使能机器人。请重新检测，必要时退出并重新打开应用。") &&
              inactive.globalStopExplanation != SafetyGate.globalEstopUnavailableReason &&
              inactive.practiceStartRefusal == inactive.globalStopExplanation && !inactive.canEnable,
              "tapUnavailable banner and Practice refusal explain inactive listener rather than asking for permission")
        inactiveTap.permissionGranted = false
        inactive.shortcuts.refresh()
        check(inactive.globalStopExplanation == SafetyGate.globalEstopUnavailableReason,
              "permissionRequired keeps the input monitoring guidance")

        let secureBannerTap = TestStopTap(enabled: true)
        let secureBanner = model(secureBannerTap)
        secureBannerTap.secureInputActive = true
        check(secureBanner.shortcuts.currentEvidence == .secureInput &&
              secureBanner.globalStopExplanation == GlobalStopEvidence.secureInputReason,
              "secure input explanation takes priority in the shared stop-gate banner")
    }

    autoSimNT4LoopbackTests(check)
    e2eProbeIsolationTests(check)
}

@MainActor
func autoSimStopGateTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    check(DSModel.isAutoSim, "separate process loaded AUTO_SIM at startup")
    let tap = TestStopTap(enabled: false)
    tap.permissionGranted = false
    let ds = DSModel(persistenceEnabled: false, globalStopTap: tap)
    ds.hidPoller = { [] }
    ds.practiceAudio.playHandler = { _ in }
    for host in ["127.0.0.1", "127.1.2.3", "::1", "localhost"] {
        ds.manualIP = host
        ds.commState = .connected(host: host)
        ds.applyE2EProbeCommand(true)
        check(ds.enabled && !ds.globalEstopReady, "E2E gate allows \(host) without claiming permission")
        check(ds.globalStopExplanation.isEmpty, "an eligible AUTO_SIM loopback shows no permission warning")
        ds.pollAndPublishSnapshot()
        ds.manualIP = "192.0.2.2"
        check(!ds.enabled && !ds.latestPublishedSnapshotEnabled && !ds.canEnable, "changing the target disarms before reconnect")
        ds.commState = .connected(host: "192.0.2.2")
        ds.applyE2EProbeCommand(true)
        ds.setEnabled(true)
        check(!ds.enabled, "a delayed probe and ordinary enable cannot drive a non-loopback target")
    }
    let ready = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    ready.hidPoller = { [] }
    ready.practiceAudio.playHandler = { _ in }
    ready.manualIP = "127.0.0.1"
    ready.commState = .connected(host: "127.0.0.1")
    ready.applyE2EProbeCommand(true)
    ready.pollAndPublishSnapshot()
    ready.manualIP = "192.0.2.2"
    check(!ready.enabled && !ready.latestPublishedSnapshotEnabled, "a live tap cannot carry a probe enable to a new target")
    ready.commState = .connected(host: "192.0.2.2")
    ready.applyE2EProbeCommand(true)
    check(!ready.enabled, "the delayed probe cannot enable a real destination even when the normal gate would allow it")
    ready.setEnabled(true)
    ready.applyE2EProbeCommand(false)
    check(ready.enabled, "a delayed probe disable cannot operate a different session")
    ready.setEnabled(false)

    autoSimNT4LoopbackTests(check)
    e2eProbeIsolationTests(check)
}
