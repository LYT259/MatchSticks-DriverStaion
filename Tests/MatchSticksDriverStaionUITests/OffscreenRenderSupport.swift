import AppKit
import SwiftUI
import DSCore

/// 固定后备缩放因子的离屏位图窗口：绝不上屏（不调用 orderFront / makeKeyAndOrderFront），
/// 在合盖或外接 1x 显示器上同样可稳定产出 1x / 2x 位图，且不依赖屏幕外坐标。
@MainActor
final class OffscreenBitmapWindow: NSWindow {
    private let fixedScale: CGFloat?

    init(size: CGSize,
         styleMask: NSWindow.StyleMask = [.borderless],
         appearance: NSAppearance.Name? = nil,
         scale: CGFloat? = nil) {
        self.fixedScale = scale
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: styleMask,
                   backing: .buffered,
                   defer: false)
        isReleasedWhenClosed = false
        if let appearance {
            self.appearance = NSAppearance(named: appearance)
        }
    }

    override var backingScaleFactor: CGFloat {
        fixedScale ?? super.backingScaleFactor
    }
}

/// 位图内容有效性度量：防止离屏渲染产生空白、全透明或单一纯色假图。
struct OffscreenBitmapContentCheck {
    let sampledPixels: Int
    let opaquePixels: Int
    let distinctBuckets: Int

    var hasVisibleContent: Bool {
        sampledPixels > 0 && opaquePixels > 0 && distinctBuckets >= 2
    }

    static func inspect(_ bitmap: NSBitmapImageRep, stride step: Int = 8) -> OffscreenBitmapContentCheck {
        let s = max(1, step)
        var sampled = 0
        var opaque = 0
        var buckets = Set<Int>()
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: s) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: s) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                sampled += 1
                if color.alphaComponent > 0.05 {
                    opaque += 1
                    let r = Int((color.redComponent * 15).rounded())
                    let g = Int((color.greenComponent * 15).rounded())
                    let b = Int((color.blueComponent * 15).rounded())
                    buckets.insert((r << 8) | (g << 4) | b)
                }
            }
        }
        return OffscreenBitmapContentCheck(sampledPixels: sampled, opaquePixels: opaque, distinctBuckets: buckets.count)
    }
}

/// 进程内窗口显示与焦点活动跟踪器：
/// - 在 `--offscreen-only` 模式下作为硬断言守卫，确认全过程未显示任何窗口且未激活应用；
/// - 在对比度量模式下（`MATCHSTICKS_UI_METRICS=1`）输出显示次数、累计可见时长与焦点切换次数。
@MainActor
final class UITestWindowActivityTracker {
    static let shared = UITestWindowActivityTracker()

    private(set) var trackedMode: String = "full"
    private(set) var visibleShowCount = 0
    private(set) var visibleWindowIds = Set<Int>()
    private(set) var keyWindowCount = 0
    private(set) var activationCount = 0
    private(set) var activationGroups: [String] = []
    private(set) var totalVisibleSeconds: TimeInterval = 0
    private(set) var executedGroups: [String] = []
    private(set) var activeShowStarts: [ObjectIdentifier: Date] = [:]
    private var observers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var started = false

    func start(mode: String) {
        stop()
        trackedMode = mode
        visibleShowCount = 0
        visibleWindowIds.removeAll()
        keyWindowCount = 0
        activationCount = 0
        activationGroups.removeAll()
        totalVisibleSeconds = 0
        executedGroups.removeAll()
        activeShowStarts.removeAll()
        started = true

        let center = NotificationCenter.default
        let myPid = ProcessInfo.processInfo.processIdentifier
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.started else { return }
                if let win = note.object as? NSWindow, win.isVisible {
                    self.keyWindowCount += 1
                }
            }
        })
        // 仅统计真实的系统前台激活：进程内为单测模拟投递的 didBecomeActiveNotification（此时 NSApp.isActive == false）不误算。
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.started, NSApp.isActive else { return }
                self.activationCount += 1
                self.activationGroups.append(self.executedGroups.last ?? "<pre-group>")
            }
        })
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.started,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier == myPid else { return }
                self.activationCount += 1
                self.activationGroups.append((self.executedGroups.last ?? "<pre-group>") + "(workspace)")
            }
        })
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.started, let window = note.object as? NSWindow else { return }
                self.noteWindowHidden(window)
            }
        })
    }

    func noteGroupExecuted(_ name: String) {
        executedGroups.append(name)
    }

    func noteWindowShown(_ window: NSWindow) {
        guard started else { return }
        let key = ObjectIdentifier(window)
        if activeShowStarts[key] == nil {
            activeShowStarts[key] = Date()
            visibleShowCount += 1
            if window.windowNumber > 0 {
                visibleWindowIds.insert(window.windowNumber)
            }
        }
    }

    func noteWindowHidden(_ window: NSWindow) {
        guard started else { return }
        let key = ObjectIdentifier(window)
        if let begin = activeShowStarts.removeValue(forKey: key) {
            totalVisibleSeconds += max(0, Date().timeIntervalSince(begin))
        }
    }

    func scanResidualVisibleWindows() -> [NSWindow] {
        NSApp.windows.filter { $0.isVisible }
    }

    func finishAndReport(shouldPrintMetrics: Bool) -> (visibleShowCount: Int, keyWindowCount: Int, activationCount: Int, totalVisibleMs: Int, residualVisibleCount: Int) {
        let now = Date()
        for (_, begin) in activeShowStarts {
            totalVisibleSeconds += max(0, now.timeIntervalSince(begin))
        }
        activeShowStarts.removeAll()
        let residual = scanResidualVisibleWindows().count
        let visibleMs = Int((totalVisibleSeconds * 1000).rounded())
        if shouldPrintMetrics {
            let actInfo = activationGroups.isEmpty ? "" : " activationGroups=\(activationGroups.joined(separator: ","))"
            print("[ui-window-metrics] mode=\(trackedMode) groups=\(executedGroups.count) shows=\(visibleShowCount) visibleMs=\(visibleMs) keyEvents=\(keyWindowCount) activations=\(activationCount) residualVisible=\(residual) appActive=\(NSApp.isActive)\(actInfo)")
        }
        stop()
        return (visibleShowCount, keyWindowCount, activationCount, visibleMs, residual)
    }

    func stop() {
        started = false
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }
}

/// 通用离屏位图渲染（不调用 orderFront，不移出屏幕坐标，使用显式位图上下文绘制）。
@MainActor
func renderOffscreenBitmap<V: View>(
    _ view: V,
    width: Int,
    height: Int,
    scale: CGFloat = 1,
    appearance: NSAppearance.Name = .aqua,
    settleSeconds: TimeInterval = 0.02
) -> (bitmap: NSBitmapImageRep?, windowWasHidden: Bool, appWasInactive: Bool) {
    let size = CGSize(width: width, height: height)
    let window = OffscreenBitmapWindow(size: size, styleMask: [.borderless], appearance: appearance, scale: scale)
    let hosting = NSHostingView(rootView: view)
    hosting.sizingOptions = []
    hosting.frame = NSRect(origin: .zero, size: size)
    window.contentView = hosting
    defer {
        window.contentView = nil
        window.close()
    }
    window.layoutIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    if settleSeconds > 0 {
        RunLoop.main.run(until: Date().addingTimeInterval(settleSeconds))
        hosting.layoutSubtreeIfNeeded()
    }
    let hidden = !window.isVisible
    let inactive = !NSApp.isActive
    let pixelsWide = max(1, Int((CGFloat(width) * scale).rounded()))
    let pixelsHigh = max(1, Int((CGFloat(height) * scale).rounded()))
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelsWide,
        pixelsHigh: pixelsHigh,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        return (nil, hidden, inactive)
    }
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    if scale != 1 {
        ctx.cgContext.scaleBy(x: scale, y: scale)
    }
    hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
    NSGraphicsContext.restoreGraphicsState()
    return (rep, hidden && !window.isVisible, inactive && !NSApp.isActive)
}
