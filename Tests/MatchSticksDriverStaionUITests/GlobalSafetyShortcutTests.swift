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
    var onPermissionChange: (@MainActor () -> Void)?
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
private final class CachedPermissionStopTap: GlobalStopTap {
    var systemGranted: Bool
    var secureInputActive = false
    var isEnabled = false
    var canEnable = true
    private(set) var installs = 0
    private(set) var permissionCacheInvalidations = 0
    private let cacheClock: () -> TimeInterval
    private lazy var preflightCache = ListenAccessPreflightCache(ttl: 0.2, now: cacheClock, query: { [unowned self] in
        self.systemGranted
    })

    init(systemGranted: Bool, cacheClock: @escaping () -> TimeInterval) {
        self.systemGranted = systemGranted
        self.cacheClock = cacheClock
    }

    var permissionGranted: Bool { preflightCache.value() }
    func invalidatePermissionCache() {
        preflightCache.invalidate()
        permissionCacheInvalidations += 1
    }
    func install(_ receive: @escaping (CGEventType, CGEvent) -> Void) {
        installs += 1
        isEnabled = permissionGranted && canEnable
    }
    func reenable() { isEnabled = permissionGranted && canEnable }
    func invalidate() { isEnabled = false }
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
    func model(_ tap: GlobalStopTap? = nil) -> DSModel {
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

    // #400：后台异步刷新模式——TTL 到期后主线程不阻塞等待慢 tccd，合并并发刷新，撤销即回调并停机，invalidate 防陈旧回写
    do {
        final class AsyncProbeState: @unchecked Sendable {
            let lock = NSLock()
            var nowValue: TimeInterval = 200
            var grantedValue = true
            var queries = 0
            var changes = 0
            let enteredSlowQuery = DispatchSemaphore(value: 0)
            let releaseSlowQuery = DispatchSemaphore(value: 0)
            let completedChange = DispatchSemaphore(value: 0)
            var blockNextQuery = false
        }
        let state = AsyncProbeState()
        let queue = DispatchQueue(label: "test.tcc-preflight-async")
        let cache = ListenAccessPreflightCache(
            ttl: 0.2,
            now: { state.lock.lock(); defer { state.lock.unlock() }; return state.nowValue },
            query: {
                state.lock.lock()
                state.queries += 1
                let shouldBlock = state.blockNextQuery
                state.blockNextQuery = false
                state.lock.unlock()
                if shouldBlock {
                    state.enteredSlowQuery.signal()
                    _ = state.releaseSlowQuery.wait(timeout: .now() + 3.0)
                }
                state.lock.lock()
                defer { state.lock.unlock() }
                return state.grantedValue
            },
            asyncRefreshQueue: queue,
            onBackgroundChange: {
                state.lock.lock()
                state.changes += 1
                state.lock.unlock()
                state.completedChange.signal()
            }
        )
        check(cache.value() && state.queries == 1, "async preflight: first read is synchronous and warms cache")
        state.lock.lock()
        state.nowValue += 0.25
        state.grantedValue = false
        state.blockNextQuery = true
        state.lock.unlock()

        let callStart = DispatchTime.now().uptimeNanoseconds
        let nonBlockingResult = cache.value()
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - callStart) / 1_000_000
        check(nonBlockingResult == true && elapsedMs < 50,
              "async preflight: expired steady-state read returns immediately without blocking on slow tccd (\(elapsedMs)ms)")
        check(state.enteredSlowQuery.wait(timeout: .now() + 2.0) == .success,
              "async preflight: background refresh started on dedicated queue")
        // 刷新在途期间多次读取必须合并，不再堆积额外查询
        for _ in 0..<10 { _ = cache.value() }
        state.lock.lock()
        let inFlightQueries = state.queries
        state.lock.unlock()
        check(inFlightQueries == 2, "async preflight: concurrent expired reads coalesce while refresh is in flight (\(inFlightQueries))")

        state.releaseSlowQuery.signal()
        check(state.completedChange.wait(timeout: .now() + 2.0) == .success,
              "async preflight: revocation fires onBackgroundChange callback")
        check(!cache.value() && state.changes == 1,
              "async preflight: refreshed revocation is immediately visible on next read")

        // invalidate 代次防护：在途旧刷新不得覆盖显式失效后的新值
        state.lock.lock()
        state.nowValue += 0.25
        state.grantedValue = false
        state.blockNextQuery = true
        state.lock.unlock()
        _ = cache.value() // 触发后台刷新（旧 generation）
        check(state.enteredSlowQuery.wait(timeout: .now() + 2.0) == .success,
              "async preflight: second slow query entered")
        cache.invalidate()
        state.lock.lock()
        state.grantedValue = true
        state.lock.unlock()
        check(cache.value() == true, "async preflight: invalidate forces synchronous fresh read")
        state.releaseSlowQuery.signal()
        queue.sync {} // 等待旧闭包跑完
        check(cache.value() == true, "async preflight: stale in-flight query cannot overwrite post-invalidate cache")

        // 接线验证：后台发现权限撤销时 ShortcutManager 立即触发失效恢复并强制失能
        let bgTap = TestStopTap(enabled: true)
        let bgModel = model(bgTap)
        bgModel.setEnabled(true)
        bgModel.pollAndPublishSnapshot()
        check(bgModel.enabled && bgModel.latestPublishedSnapshotEnabled, "bg revocation fixture starts enabled")
        bgTap.permissionGranted = false
        bgTap.onPermissionChange?()
        check(!bgModel.enabled && !bgModel.latestPublishedSnapshotEnabled && !bgModel.canEnable,
              "bg revocation callback immediately disarms driving and blocks re-enable")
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

    // 截止边界与日志真实性（#528）：注入时钟与假 tap，不真实等待 120 秒
    do {
        let permissionTimeoutText = tr("输入监控自动检测超时，仍未授权；开启后请点击「重新检测」。")
        let tapUnavailableText = tr("输入监控已授权，但监听器未启动，无法使能机器人。请重新检测，必要时退出并重新打开应用。")
        func newLogs(_ ds: DSModel, from start: Int) -> [String] {
            ds.dsEvents.dropFirst(start).map(\.text)
        }
        func beginPoll(_ tap: TestStopTap, start: TimeInterval = 1_700_000_000)
            -> (ds: DSModel, setElapsed: (TimeInterval) -> Void, requests: () -> Int) {
            tap.permissionGranted = false
            let ds = model(tap)
            var elapsed: TimeInterval = 0
            var requests = 0
            ds.shortcuts.openListenSettings = {}
            ds.shortcuts.now = { Date(timeIntervalSince1970: start + elapsed) }
            ds.shortcuts.requestPermissionWithRecovery(requestAccess: { requests += 1; return false })
            check(ds.shortcuts.hasActivePermissionPoll && requests == 1 && !ds.globalEstopReady,
                  "permission poll fixture starts active and fail-closed")
            return (ds, { elapsed = $0 }, { requests })
        }

        let earlyTap = TestStopTap(enabled: false)
        let early = beginPoll(earlyTap)
        early.setElapsed(119.5)
        earlyTap.permissionGranted = true
        let earlyLogStart = early.ds.dsEvents.count
        early.ds.shortcuts.pollPermissionRecoveryTick()
        check(early.ds.shortcuts.currentEvidence == .ready && early.ds.globalEstopReady &&
              !early.ds.shortcuts.hasActivePermissionPoll && earlyTap.installs == 1 &&
              newLogs(early.ds, from: earlyLogStart).isEmpty && !early.ds.enabled &&
              !early.ds.estopEngaged && early.requests() == 1,
              "#528 截止前恢复只安装监听并停止轮询，不写超时日志也不自动使能")

        let edgeTap = TestStopTap(enabled: false)
        let edge = beginPoll(edgeTap)
        edge.setElapsed(119.999)
        let edgePreLogStart = edge.ds.dsEvents.count
        edge.ds.shortcuts.pollPermissionRecoveryTick()
        check(edge.ds.shortcuts.hasActivePermissionPoll && !edge.ds.globalEstopReady &&
              newLogs(edge.ds, from: edgePreLogStart).isEmpty,
              "#528 截止前 1ms 尚未授权时不提前判超时")
        edge.setElapsed(120)
        edgeTap.permissionGranted = true
        let edgeLogStart = edge.ds.dsEvents.count
        edge.ds.shortcuts.pollPermissionRecoveryTick()
        check(edge.ds.shortcuts.currentEvidence == .ready && edge.ds.globalEstopReady &&
              !edge.ds.shortcuts.hasActivePermissionPoll && edgeTap.installs == 1 &&
              newLogs(edge.ds, from: edgeLogStart).isEmpty && !edge.ds.enabled && !edge.ds.estopEngaged,
              "#528 恰好在截止时刻恢复权限时刷新成功且不写超时未授权日志")

        for delay: TimeInterval in [0.5, 17.0] {
            let delayedTap = TestStopTap(enabled: false)
            let delayed = beginPoll(delayedTap)
            delayed.setElapsed(120 + delay)
            delayedTap.permissionGranted = true
            let logStart = delayed.ds.dsEvents.count
            delayed.ds.shortcuts.pollPermissionRecoveryTick()
            check(delayed.ds.shortcuts.currentEvidence == .ready && delayed.ds.globalEstopReady &&
                  !delayed.ds.shortcuts.hasActivePermissionPoll && delayedTap.installs == 1 &&
                  newLogs(delayed.ds, from: logStart).isEmpty && !delayed.ds.enabled &&
                  !delayed.ds.estopEngaged,
                  "#528 主线程延迟超过截止时刻后才发现已授权时按当前真实状态恢复（延迟 \(delay)s）")
        }

        let deniedTap = TestStopTap(enabled: false)
        let denied = beginPoll(deniedTap)
        denied.setElapsed(119.5)
        let deniedPreLogStart = denied.ds.dsEvents.count
        denied.ds.shortcuts.pollPermissionRecoveryTick()
        check(denied.ds.shortcuts.hasActivePermissionPoll && !denied.ds.globalEstopReady &&
              newLogs(denied.ds, from: deniedPreLogStart).isEmpty,
              "#528 截止前未授权保持轮询且不误报超时")
        denied.setElapsed(120)
        let deniedLogStart = denied.ds.dsEvents.count
        denied.ds.shortcuts.pollPermissionRecoveryTick()
        let deniedLogs = newLogs(denied.ds, from: deniedLogStart)
        check(!denied.ds.shortcuts.hasActivePermissionPoll &&
              denied.ds.shortcuts.currentEvidence == .permissionRequired &&
              !denied.ds.globalEstopReady && !denied.ds.canEnable &&
              deniedLogs.count == 1 && deniedLogs.first?.hasSuffix(permissionTimeoutText) == true &&
              denied.requests() == 1,
              "#528 权限确实未授予时超时只写一次准确的未授权原因")
        denied.ds.setEnabled(true)
        check(!denied.ds.enabled && !denied.ds.canEnable, "#528 超时后使能门禁仍 fail-closed")
        denied.setElapsed(400)
        let deniedRepeatLogStart = denied.ds.dsEvents.count
        denied.ds.shortcuts.pollPermissionRecoveryTick()
        check(newLogs(denied.ds, from: deniedRepeatLogStart).isEmpty && denied.requests() == 1,
              "#528 超时停止后再次进入 tick 不重复写超时日志也不重发权限请求")

        let securePollTap = TestStopTap(enabled: false)
        let securePoll = beginPoll(securePollTap)
        securePollTap.permissionGranted = true
        securePollTap.secureInputActive = true
        securePoll.setElapsed(2)
        let secureEarlyLogStart = securePoll.ds.dsEvents.count
        securePoll.ds.shortcuts.pollPermissionRecoveryTick()
        check(securePoll.ds.shortcuts.currentEvidence == .secureInput &&
              !securePoll.ds.globalEstopReady && !securePoll.ds.canEnable &&
              securePoll.ds.shortcuts.hasActivePermissionPoll &&
              securePollTap.installs == 1 && newLogs(securePoll.ds, from: secureEarlyLogStart).isEmpty,
              "#528 已授权但 Secure Input 未解除时按 secureInput 证据保持未就绪并继续有界等待")
        securePollTap.secureInputActive = false
        securePoll.setElapsed(118)
        let secureRecoverLogStart = securePoll.ds.dsEvents.count
        securePoll.ds.shortcuts.pollPermissionRecoveryTick()
        check(securePoll.ds.shortcuts.currentEvidence == .ready && securePoll.ds.globalEstopReady &&
              !securePoll.ds.shortcuts.hasActivePermissionPoll &&
              newLogs(securePoll.ds, from: secureRecoverLogStart).isEmpty && !securePoll.ds.enabled,
              "#528 截止前解除 Secure Input 后自动恢复监听且不写超时日志")

        for (label, elapsedAtTick) in [("exact-deadline", 120.0), ("main-thread-delay", 131.5)] {
            let secDeadlineTap = TestStopTap(enabled: false)
            let secDeadline = beginPoll(secDeadlineTap)
            secDeadlineTap.permissionGranted = true
            secDeadlineTap.secureInputActive = true
            secDeadline.setElapsed(1)
            secDeadline.ds.shortcuts.pollPermissionRecoveryTick()
            secDeadline.setElapsed(elapsedAtTick)
            let logStart = secDeadline.ds.dsEvents.count
            secDeadline.ds.shortcuts.pollPermissionRecoveryTick()
            let logs = newLogs(secDeadline.ds, from: logStart)
            let expectedLog = tr("输入监控自动检测超时：%@", GlobalStopEvidence.secureInputReason)
            check(!secDeadline.ds.shortcuts.hasActivePermissionPoll &&
                  secDeadline.ds.shortcuts.currentEvidence == .secureInput &&
                  !secDeadline.ds.globalEstopReady && !secDeadline.ds.canEnable &&
                  logs.count == 1 && logs.first?.hasSuffix(expectedLog) == true &&
                  logs.first?.hasSuffix(permissionTimeoutText) == false &&
                  secDeadline.requests() == 1,
                  "#528 截止时 Secure Input 阻断记真实原因而非仍未授权（\(label)）")
            secDeadline.ds.setEnabled(true)
            check(!secDeadline.ds.enabled, "#528 Secure Input 超时后使能仍被拒绝（\(label)）")
            secDeadlineTap.secureInputActive = false
            let afterLogStart = secDeadline.ds.dsEvents.count
            secDeadline.ds.shortcuts.refresh()
            secDeadline.ds.shortcuts.pollPermissionRecoveryTick()
            check(secDeadline.ds.globalEstopReady && secDeadline.ds.shortcuts.currentEvidence == .ready &&
                  !secDeadline.ds.shortcuts.hasActivePermissionPoll && !secDeadline.ds.enabled &&
                  newLogs(secDeadline.ds, from: afterLogStart).isEmpty,
                  "#528 Secure Input 超时后手动恢复不写误导日志也不自动使能（\(label)）")
        }

        for (label, elapsedAtTick) in [("exact-deadline", 120.0), ("main-thread-delay", 126.25)] {
            let tapFail = TestStopTap(enabled: false)
            tapFail.canEnable = false
            let failedListener = beginPoll(tapFail)
            tapFail.permissionGranted = true
            failedListener.setElapsed(1)
            let earlyLogStart = failedListener.ds.dsEvents.count
            failedListener.ds.shortcuts.pollPermissionRecoveryTick()
            check(tapFail.installs == 1 && failedListener.ds.shortcuts.currentEvidence == .tapUnavailable &&
                  !failedListener.ds.globalEstopReady && !failedListener.ds.canEnable &&
                  failedListener.ds.shortcuts.hasActivePermissionPoll &&
                  newLogs(failedListener.ds, from: earlyLogStart).isEmpty,
                  "#528 监听器未启动时轮询按 tapUnavailable 保持 fail-closed（\(label)）")
            failedListener.setElapsed(elapsedAtTick)
            let logStart = failedListener.ds.dsEvents.count
            failedListener.ds.shortcuts.pollPermissionRecoveryTick()
            let logs = newLogs(failedListener.ds, from: logStart)
            let expectedLog = tr("输入监控自动检测超时：%@", tapUnavailableText)
            check(!failedListener.ds.shortcuts.hasActivePermissionPoll &&
                  failedListener.ds.shortcuts.currentEvidence == .tapUnavailable &&
                  !failedListener.ds.globalEstopReady && !failedListener.ds.canEnable &&
                  logs.count == 1 && logs.first?.hasSuffix(expectedLog) == true &&
                  logs.first?.hasSuffix(permissionTimeoutText) == false &&
                  failedListener.requests() == 1,
                  "#528 监听器未启动的超时日志说明监听器原因而非仍未授权（\(label)）")
            failedListener.ds.setEnabled(true)
            check(!failedListener.ds.enabled, "#528 监听器未启动超时后使能仍被拒绝（\(label)）")
        }

        let lateInstallTap = TestStopTap(enabled: false)
        lateInstallTap.canEnable = false
        let lateInstall = beginPoll(lateInstallTap)
        lateInstallTap.permissionGranted = true
        lateInstall.setElapsed(119)
        lateInstall.ds.shortcuts.pollPermissionRecoveryTick()
        lateInstallTap.canEnable = true
        lateInstall.setElapsed(120)
        let lateInstallLogStart = lateInstall.ds.dsEvents.count
        lateInstall.ds.shortcuts.pollPermissionRecoveryTick()
        check(lateInstall.ds.shortcuts.currentEvidence == .ready && lateInstall.ds.globalEstopReady &&
              !lateInstall.ds.shortcuts.hasActivePermissionPoll && !lateInstall.ds.enabled &&
              newLogs(lateInstall.ds, from: lateInstallLogStart).isEmpty,
              "#528 监听器启动失败在截止时刻恢复时不写超时失败日志")

        var cacheClock: TimeInterval = 100
        let cachedTap = CachedPermissionStopTap(systemGranted: false, cacheClock: { cacheClock })
        let cachedDS = model(cachedTap)
        check(!cachedTap.permissionGranted && !cachedDS.globalEstopReady,
              "#528 缓存夹具先缓存未授权 false")
        cacheClock += 0.05
        cachedTap.systemGranted = true
        cachedDS.shortcuts.refresh()
        check(cachedDS.globalEstopReady && cachedTap.installs == 1 &&
              cachedTap.permissionCacheInvalidations > 0 && !cachedDS.enabled &&
              cachedDS.shortcuts.currentEvidence == .ready,
              "#528 手动 refresh 先失效权限预检缓存，立即安装新授权监听而不读陈旧 false")

        let recheckTap = TestStopTap(enabled: false)
        let recheck = beginPoll(recheckTap)
        recheck.ds.shortcuts.refresh()
        recheck.ds.shortcuts.refresh()
        check(recheck.ds.shortcuts.hasActivePermissionPoll && !recheck.ds.globalEstopReady &&
              recheckTap.installs == 0, "#528 未授权时重复手动刷新保持轮询且不创建监听")
        recheckTap.permissionGranted = true
        recheck.ds.shortcuts.refresh()
        let recheckLogStart = recheck.ds.dsEvents.count
        recheck.ds.shortcuts.refresh()
        recheck.ds.shortcuts.pollPermissionRecoveryTick()
        recheck.ds.shortcuts.pollPermissionRecoveryTick()
        check(recheck.ds.globalEstopReady && !recheck.ds.shortcuts.hasActivePermissionPoll &&
              recheckTap.installs == 1 && newLogs(recheck.ds, from: recheckLogStart).isEmpty &&
              !recheck.ds.enabled,
              "#528 轮询中手动恢复立即停轮询，重复 refresh 与迟到 tick 幂等无副作用")

        let cancelTap = TestStopTap(enabled: false)
        let cancelled = beginPoll(cancelTap)
        cancelled.setElapsed(30)
        cancelled.ds.shortcuts.stopPermissionPolling()
        cancelTap.permissionGranted = true
        cancelled.setElapsed(300)
        let cancelLogStart = cancelled.ds.dsEvents.count
        cancelled.ds.shortcuts.pollPermissionRecoveryTick()
        check(!cancelled.ds.shortcuts.hasActivePermissionPoll && cancelTap.installs == 0 &&
              !cancelled.ds.globalEstopReady && newLogs(cancelled.ds, from: cancelLogStart).isEmpty,
              "#528 主动取消轮询后迟到 tick 完全无效")
        cancelled.ds.shortcuts.refresh()
        check(cancelled.ds.globalEstopReady && cancelTap.installs == 1 && !cancelled.ds.enabled &&
              newLogs(cancelled.ds, from: cancelLogStart).isEmpty,
              "#528 取消轮询后手动 refresh 恢复监听且不补写超时日志")

        let uninstallTap = TestStopTap(enabled: false)
        let uninstalling = beginPoll(uninstallTap)
        uninstalling.setElapsed(10)
        uninstalling.ds.shortcuts.uninstall()
        uninstallTap.permissionGranted = true
        uninstalling.setElapsed(500)
        let uninstallLogStart = uninstalling.ds.dsEvents.count
        uninstalling.ds.shortcuts.pollPermissionRecoveryTick()
        check(!uninstalling.ds.shortcuts.hasActivePermissionPoll && uninstallTap.installs == 0 &&
              newLogs(uninstalling.ds, from: uninstallLogStart).isEmpty,
              "#528 uninstall 停止轮询后迟到 tick 不复活监听也不写超时日志")

        let restartTap = TestStopTap(enabled: false)
        restartTap.permissionGranted = false
        let restartBase = Date(timeIntervalSince1970: 1_700_100_000)
        var restartNow = restartBase
        var restartRequests = 0
        var restartOpens = 0
        let restarting = model(restartTap)
        restarting.shortcuts.openListenSettings = { restartOpens += 1 }
        restarting.shortcuts.now = { restartNow }
        restarting.shortcuts.requestPermissionWithRecovery(requestAccess: { restartRequests += 1; return false })
        restartNow = restartBase.addingTimeInterval(60)
        restarting.shortcuts.requestPermissionWithRecovery(requestAccess: { restartRequests += 1; return false })
        check(restartRequests == 2 && restartOpens == 2 && restarting.shortcuts.hasActivePermissionPoll,
              "#528 轮询中再次显式请求会重启一次有界轮询并重算截止")
        restartNow = restartBase.addingTimeInterval(125)
        let restartEarlyLogStart = restarting.dsEvents.count
        restarting.shortcuts.pollPermissionRecoveryTick()
        check(restarting.shortcuts.hasActivePermissionPoll && !restarting.globalEstopReady &&
              newLogs(restarting, from: restartEarlyLogStart).isEmpty,
              "#528 重启后的轮询不使用旧截止误报超时")
        restartNow = restartBase.addingTimeInterval(180)
        let restartTimeoutLogStart = restarting.dsEvents.count
        restarting.shortcuts.pollPermissionRecoveryTick()
        let restartLogs = newLogs(restarting, from: restartTimeoutLogStart)
        check(!restarting.shortcuts.hasActivePermissionPoll && !restarting.globalEstopReady &&
              restartLogs.count == 1 && restartLogs.first?.hasSuffix(permissionTimeoutText) == true &&
              restartRequests == 2,
              "#528 重启后的轮询在新截止准确超时一次且轮询不发权限请求")

        let activeGrantTap = TestStopTap(enabled: false)
        activeGrantTap.permissionGranted = false
        let activeGrant = model(activeGrantTap)
        var activeGrantReq = 0
        var activeGrantOpen = 0
        activeGrant.shortcuts.openListenSettings = { activeGrantOpen += 1 }
        activeGrant.shortcuts.now = { restartBase }
        activeGrant.shortcuts.requestPermissionWithRecovery(requestAccess: { activeGrantReq += 1; return false })
        activeGrantTap.permissionGranted = true
        activeGrant.shortcuts.requestPermissionWithRecovery(requestAccess: { activeGrantReq += 1; return true })
        check(activeGrantReq == 1 && activeGrantOpen == 1 && activeGrant.globalEstopReady &&
              !activeGrant.shortcuts.hasActivePermissionPoll && !activeGrant.enabled,
              "#528 轮询中再次点击时已获授权则直接恢复监听，不重发请求也不开设置页")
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
