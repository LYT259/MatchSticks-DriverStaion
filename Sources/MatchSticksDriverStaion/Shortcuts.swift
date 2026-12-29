import AppKit
import CoreGraphics
import Carbon.HIToolbox
import DSCore

enum GlobalStopEvidence {
    case permissionRequired, tapUnavailable, secureInput, ready

    static var secureInputReason: String {
        tr("macOS 安全输入正在阻止全局停机键。请退出密码输入或关闭终端的安全键盘输入，然后重新检测。")
    }

    static var tapUnavailableReason: String {
        tr("输入监控已授权，但监听器未启动，无法使能机器人。请重新检测，必要时退出并重新打开应用。")
    }
}

@MainActor
protocol GlobalStopTap: AnyObject {
    var permissionGranted: Bool { get }
    var secureInputActive: Bool { get }
    var isEnabled: Bool { get }
    var onPermissionChange: (@MainActor () -> Void)? { get set }
    func install(_ receive: @escaping (CGEventType, CGEvent) -> Void)
    func reenable()
    func invalidate()
    func invalidatePermissionCache()
}

extension GlobalStopTap {
    var onPermissionChange: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }
}

/// TCC 预检结果的极短 TTL 缓存（#494、#400）：CGPreflightListenEventAccess 每次都要走 XPC 往返，
/// 镜像同步与多视图派生属性在同一帧里反复读 globalEstopReady 时会在主线程背靠背等 tccd；
/// 高负载下 tccd 响应变慢甚至会直接冻结主线程触发 200ms 看门狗。
/// - 生产环境（`asyncRefreshQueue != nil`）：首次读取或显式 `invalidate()`（启动、手动刷新、权限恢复轮询）
///   同步取最新值；稳态 50Hz 读取在 TTL 到期时直接返回缓存值，并把合并后的后台刷新派发到专用队列，
///   绝不在主线程同步等待 tccd XPC；后台发现权限翻转（尤其撤销）立即回调通知主线程执行安全检查。
/// - `tap.isEnabled` 与 `secureInputActive` 不缓存、每次实时读——权限被撤销时系统会立即禁用事件 tap
///   并投递 `tapDisabled` 回调，缓存里旧的 `true` 绝不会单独把 globalStop 判成 ready。
/// - 默认 `asyncRefreshQueue == nil` 保持同步语义供确定性单测使用；时钟倒退或显式 invalidate 立即重查。
final class ListenAccessPreflightCache: @unchecked Sendable {
    private let lock = NSLock()
    private let ttl: TimeInterval
    private let now: () -> TimeInterval
    private let query: () -> Bool
    private let asyncRefreshQueue: DispatchQueue?
    private let onBackgroundChange: (() -> Void)?
    private var cachedValue = false
    private var cachedAt: TimeInterval = -.infinity
    private var hasCached = false
    private var refreshInFlight = false
    private var generation: UInt64 = 0

    init(ttl: TimeInterval = 0.2,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         query: @escaping () -> Bool = { CGPreflightListenEventAccess() },
         asyncRefreshQueue: DispatchQueue? = nil,
         onBackgroundChange: (() -> Void)? = nil) {
        self.ttl = ttl
        self.now = now
        self.query = query
        self.asyncRefreshQueue = asyncRefreshQueue
        self.onBackgroundChange = onBackgroundChange
    }

    func value() -> Bool {
        let t = now()
        lock.lock()
        if hasCached && t >= cachedAt && t - cachedAt < ttl {
            let current = cachedValue
            lock.unlock()
            return current
        }
        if hasCached, let queue = asyncRefreshQueue {
            let current = cachedValue
            if !refreshInFlight {
                refreshInFlight = true
                let expectedGeneration = generation
                lock.unlock()
                queue.async { [weak self] in
                    guard let self else { return }
                    let fresh = self.query()
                    let completedAt = self.now()
                    var changed = false
                    self.lock.lock()
                    self.refreshInFlight = false
                    if self.generation == expectedGeneration {
                        changed = !self.hasCached || self.cachedValue != fresh
                        self.cachedValue = fresh
                        self.cachedAt = completedAt
                        self.hasCached = true
                    }
                    self.lock.unlock()
                    if changed { self.onBackgroundChange?() }
                }
                return current
            }
            lock.unlock()
            return current
        }
        let expectedGeneration = generation
        lock.unlock()

        let fresh = query()
        lock.lock()
        if generation == expectedGeneration {
            cachedValue = fresh
            cachedAt = t
            hasCached = true
        }
        lock.unlock()
        return fresh
    }

    func invalidate() {
        lock.lock()
        generation &+= 1
        hasCached = false
        cachedAt = -.infinity
        lock.unlock()
    }
}

@MainActor
final class SessionStopTap: GlobalStopTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var receive: ((CGEventType, CGEvent) -> Void)?
    var onPermissionChange: (@MainActor () -> Void)?
    private lazy var preflightCache: ListenAccessPreflightCache = {
        let queue = DispatchQueue(label: "matchsticks.driverstaion.tcc-preflight", qos: .userInitiated)
        return ListenAccessPreflightCache(
            ttl: 0.2,
            asyncRefreshQueue: queue,
            onBackgroundChange: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.onPermissionChange?() }
                }
            }
        )
    }()

    var permissionGranted: Bool { preflightCache.value() }
    var secureInputActive: Bool { IsSecureEventInputEnabled() }
    var isEnabled: Bool {
        guard let port, let source, CFMachPortIsValid(port), CFRunLoopSourceIsValid(source) else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    func install(_ receive: @escaping (CGEventType, CGEvent) -> Void) {
        invalidate()
        preflightCache.invalidate()
        guard permissionGranted else { return }
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, context in
                if let context {
                    // The source is installed exclusively on the main run loop, including event tracking.
                    MainActor.assumeIsolated {
                        Unmanaged<SessionStopTap>.fromOpaque(context).takeUnretainedValue().receive?(type, event)
                    }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return
        }
        self.receive = receive
        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        reenable()
    }

    func reenable() {
        if let port { CGEvent.tapEnable(tap: port, enable: true) }
    }

    func invalidate() {
        if let source { CFRunLoopSourceInvalidate(source) }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
        receive = nil
    }

    func invalidatePermissionCache() { preflightCache.invalidate() }

    deinit {
        if let source { CFRunLoopSourceInvalidate(source) }
        if let port { CFMachPortInvalidate(port) }
    }
}

enum SafetyShortcut {
    enum Source { case local, session }
    enum Action { case estop, disable, autonomousStop }

    static func action(code: UInt16, source: Source, enabled: Bool, practice: Bool, autonomous: Bool,
                       textFocused: Bool, commandModified: Bool) -> Action? {
        // While driving, a modifier must never mask a stop. Idle foreground editing and
        // Command/Control/Option chords belong to the operator's application.
        if !enabled && !practice && (source == .session || textFocused || commandModified) { return nil }
        switch code {
        case 49: return .estop
        case 36, 76: return .disable
        case 51 where enabled && autonomous: return .autonomousStop
        default: return nil
        }
    }
}

@MainActor
@Observable
final class ShortcutManager: NSObject {
    @ObservationIgnored weak var model: DSModel?
    @ObservationIgnored private let tap: GlobalStopTap
    @ObservationIgnored private var monitors: [Any] = []
    @ObservationIgnored private var pressedKeys = Set<UInt16>()
    // Both APIs see the same hardware timestamp. Keep only handled stop keys (at most four).
    @ObservationIgnored private var lastHandled: [UInt16: CGEventTimestamp] = [:]
    private(set) var evidence: GlobalStopEvidence = .permissionRequired
    @ObservationIgnored var openListenSettings: () -> Void = {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored private var permissionPollTimer: Timer?
    private var pollDeadline: Date = .distantPast

    var hasActivePermissionPoll: Bool { permissionPollTimer != nil }

    func stopPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    // 已授权只恢复监听，绝不重发系统权限请求去碰已有授权记录（部分系统代理会把它改写成拒绝）。
    // requestAccess 只作为本次调用的参数传入：轮询方法拿不到它，后台不可能自动发起权限请求。
    // 未授权先尝试一次原生请求；仍无权限则打开系统设置输入监控页，用限时轮询自动接管用户在设置里的授权。
    func requestPermissionWithRecovery(requestAccess: () -> Bool) {
        stopPermissionPolling()
        tap.invalidatePermissionCache()
        refresh()
        if tap.permissionGranted { return }

        _ = requestAccess()
        tap.invalidatePermissionCache()
        refresh()
        if tap.permissionGranted { return }

        openListenSettings()
        pollDeadline = now().addingTimeInterval(120)
        let timer = Timer(timeInterval: 0.5, target: self, selector: #selector(permissionPollTimerFired), userInfo: nil, repeats: true)
        permissionPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        model?.log(tr("已打开系统设置的输入监控页，正在自动等待授权；授权后会自动恢复监听，不会自动使能机器人。"))
    }

    @objc private func permissionPollTimerFired() {
        pollPermissionRecoveryTick()
    }

    func pollPermissionRecoveryTick() {
        guard permissionPollTimer != nil else { return }
        tap.invalidatePermissionCache()
        if now() >= pollDeadline {
            stopPermissionPolling()
            refresh()
            switch currentEvidence {
            case .ready:
                return
            case .permissionRequired:
                model?.log(tr("输入监控自动检测超时，仍未授权；开启后请点击「重新检测」。"))
            case .secureInput:
                model?.log(tr("输入监控自动检测超时：%@", GlobalStopEvidence.secureInputReason))
            case .tapUnavailable:
                model?.log(tr("输入监控自动检测超时：%@", GlobalStopEvidence.tapUnavailableReason))
            }
            return
        }
        if tap.permissionGranted { refresh() }
        if isReady { stopPermissionPolling() }
    }

    var globalStopUnavailableExplanation: String {
        switch currentEvidence {
        case .ready: return ""
        case .secureInput: return GlobalStopEvidence.secureInputReason
        case .tapUnavailable: return GlobalStopEvidence.tapUnavailableReason
        case .permissionRequired: return SafetyGate.globalEstopUnavailableReason
        }
    }

    init(tap: GlobalStopTap) {
        self.tap = tap
        super.init()
        evidence = liveEvidence
        tap.onPermissionChange = { [weak self] in
            self?.handleBackgroundPermissionChange()
        }
    }

    private func handleBackgroundPermissionChange() {
        if evidence == .ready && liveEvidence != .ready {
            recoverDisabledTap()
        } else {
            publishEvidence()
        }
    }

    private var liveEvidence: GlobalStopEvidence {
        guard tap.permissionGranted else { return .permissionRequired }
        guard tap.isEnabled else { return .tapUnavailable }
        return tap.secureInputActive ? .secureInput : .ready
    }

    var currentEvidence: GlobalStopEvidence {
        // Observe the published state for SwiftUI, and require fresh system evidence before enabling.
        let confirmed = evidence == .ready
        let current = liveEvidence
        return current == .ready && !confirmed ? .tapUnavailable : current
    }
    var isReady: Bool { currentEvidence == .ready }

    func refresh() {
        // 显式刷新先取最新权限（重新检测 / 回前台 / 页面出现），高频 globalEstopReady 读取仍走 #494 TTL 缓存
        tap.invalidatePermissionCache()
        if evidence == .ready && liveEvidence != .ready { recoverDisabledTap() }
        if tap.permissionGranted && !tap.isEnabled {
            tap.install { [weak self] type, event in self?.receive(type, event) }
        }
        if !tap.permissionGranted { tap.invalidate() }
        publishEvidence()
        if isReady { stopPermissionPolling() }
    }

    private func publishEvidence() {
        let current = liveEvidence
        if evidence != current {
            evidence = current
            model?.refreshAIState()
        }
    }

    // The callback retries the existing port first. Losing either piece of evidence trips
    // the interlock synchronously, even during a disabled Practice countdown.
    func recoverDisabledTap() {
        tap.reenable()
        let enabled = tap.isEnabled
        if !enabled || !tap.permissionGranted { tap.invalidate() }
        publishEvidence()
        if evidence != .ready { model?.stopForGlobalEstopLoss() }
    }

    // Secure Event Input suppresses key delivery without necessarily disabling the port.
    // Sample the read-only system flag before publishing each active control snapshot.
    func checkSecureInputWhileDriving() {
        guard evidence == .ready, tap.secureInputActive else { return }
        publishEvidence()
        model?.stopForGlobalEstopLoss()
    }

    func checkWhileDriving() {
        guard evidence == .ready, liveEvidence != .ready else { return }
        recoverDisabledTap()
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            recoverDisabledTap()
        case .keyDown:
            guard let code = UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return }
            _ = handleSafetyKey(code: code, timestamp: event.timestamp, source: .session)
        default: break
        }
    }

    func install() {
        guard monitors.isEmpty else { return }
        let down = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.localKeyDown(event, in: event.window ?? NSApp.keyWindow)
        }
        let up = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            self?.pressedKeys.remove(event.keyCode)
            return event
        }
        let mouse = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            guard let window = event.window, Self.isTextInput(window.firstResponder),
                  let input = window.firstResponder as? NSView else { return event }
            if !input.convert(input.bounds, to: nil).contains(event.locationInWindow) {
                window.makeFirstResponder(nil)
            }
            return event
        }
        monitors = [down, up, mouse].compactMap { $0 }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(becameActive(_:)), name: NSApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(resignedActive(_:)), name: NSApplication.didResignActiveNotification, object: nil)
        refresh()
    }

    @objc private func becameActive(_ notification: Notification) { refresh() }
    @objc private func resignedActive(_ notification: Notification) { pressedKeys.removeAll() }

    func uninstall() {
        stopPermissionPolling()
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        NotificationCenter.default.removeObserver(self)
        pressedKeys.removeAll()
        lastHandled.removeAll()
        tap.invalidate()
        publishEvidence()
        model?.stopForGlobalEstopLoss()
    }

    func localKeyDown(_ event: NSEvent, in window: NSWindow?) -> NSEvent? {
        let focused = Self.isTextInput(window?.firstResponder)
        let commandModified = !event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if handleSafetyKey(code: event.keyCode,
                           timestamp: event.cgEvent?.timestamp ?? UInt64((event.timestamp * 1e9).rounded()),
                           source: .local, textFocused: focused, commandModified: commandModified,
                           endEditing: { Self.endEditingForStop(in: window) }) { return nil }

        if focused { return event }
        pressedKeys.insert(event.keyCode)
        switch event.keyCode {
        case 42 where pressedKeys.contains(33) && pressedKeys.contains(30):
            model?.setEnabled(true)
        case 34 where pressedKeys.contains(53):
            model?.resetEstop()
        case 122:
            model?.rescanJoysticks()
        default: return event
        }
        return nil
    }

    // true asks only the local AppKit caller to swallow the key. The passive session tap
    // always passes the event on. A global-first stop must still dismiss a focused editor.
    @discardableResult
    func handleSafetyKey(code: UInt16, timestamp: CGEventTimestamp, source: SafetyShortcut.Source,
                         textFocused: Bool = false, commandModified: Bool = false,
                         endEditing: () -> Void = {}) -> Bool {
        guard let model else { return false }
        if timestamp == 0 || lastHandled[code] != timestamp {
            guard let action = SafetyShortcut.action(code: code, source: source, enabled: model.enabled,
                practice: model.practiceActive || model.aiEngaged, autonomous: model.mode == .autonomous,
                textFocused: textFocused, commandModified: commandModified) else { return false }
            lastHandled[code] = timestamp
            switch action {
            case .estop: model.triggerEstop(source: source == .session ? .globalShortcut : .localShortcut)
            case .disable: model.setEnabled(false)
            case .autonomousStop: model.aStop()
            }
        }
        if source == .local && textFocused { endEditing() }
        return true
    }

    private static func endEditingForStop(in window: NSWindow?) {
        if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
           let control = editor.delegate as? NSControl {
            _ = control.abortEditing()
        }
        window?.makeFirstResponder(nil)
    }

    private static func isTextInput(_ responder: NSResponder?) -> Bool {
        responder is NSTextView || responder is NSTextField
    }
}
