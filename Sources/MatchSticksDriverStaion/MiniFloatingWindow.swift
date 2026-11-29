import SwiftUI

// MARK: - Mini 贴底悬浮窗（整幅宽度）
//
// Mini 固定在目标屏可见区的底边：横向占满（从可见区最左到最右），高度 = 内容高度 + 标题栏，
// 贴在 Dock 之上。浮在其它应用之上、跟随所有 Space、可贴在全屏应用旁边；不可拖动、不可缩放。
//
// 稳定性：配置必须幂等——只有窗口的实际 frame 与目标不一致时才 setFrame，而且重入会被挡住。
// 配置器自己触发的 didMove / didResize 会再次进入配置函数；不加这两道闸，它会和系统 / SwiftUI
// 的尺寸约束互相拉扯，窗口在两个位置之间来回跳（2026-11-29 用户反馈：从别的应用切回来时
// Mini 左右抖动）。每次真正改了 frame 都写一行诊断日志，再出现抖动能直接从日志看出是谁在动。

@MainActor
enum MiniFloatingWindow {
    /// 内容区高度（pt）。场景声明的最小高度与它一致，窗口不会被自身的最小尺寸约束顶高或压扁。
    static let contentHeight: CGFloat = 200

    /// 贴底整幅的目标 frame：x / 宽度取可见区，高度 = 内容高度 + 标题栏，贴可见区底边。
    static func bottomFrame(for screen: NSScreen, titleBarHeight: CGFloat) -> NSRect {
        let visible = screen.visibleFrame
        let height = min(contentHeight + max(0, titleBarHeight), visible.height)
        return NSRect(x: visible.minX,
                      y: visible.minY,
                      width: visible.width,
                      height: height)
    }

    /// frame 是否已经落在目标上。留半点容差：Retina 上系统对齐到半点，逐位比较会把
    /// 0.5pt 的取整差当成「位置变了」而反复 setFrame。
    static func isDocked(_ frame: NSRect, to target: NSRect) -> Bool {
        abs(frame.minX - target.minX) <= 0.5 && abs(frame.minY - target.minY) <= 0.5
            && abs(frame.width - target.width) <= 0.5 && abs(frame.height - target.height) <= 0.5
    }

    static func configure(_ window: NSWindow, on screen: NSScreen?) {
        guard let screen else { return }
        window.level = .floating
        window.hidesOnDeactivate = false
        var behavior = window.collectionBehavior
        behavior.insert(.canJoinAllSpaces)
        behavior.insert(.fullScreenAuxiliary)
        behavior.remove(.moveToActiveSpace)
        window.collectionBehavior = behavior
        window.styleMask.remove(.resizable)
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.isMovable = false
        // 标题栏高度取 contentLayoutRect：SwiftUI 的场景窗口是全尺寸内容视图，
        // contentRect(forFrameRect:) 与 frame 同高，用它算出来是 0——那会让目标高度比系统要求的
        // 少一个标题栏，窗口在两个高度之间来回跳（2026-11-29 真机诊断日志实测 228 ↔ 200）。
        let titleBarHeight = max(0, window.frame.height - window.contentLayoutRect.height)
        let target = bottomFrame(for: screen, titleBarHeight: titleBarHeight)
        guard !isDocked(window.frame, to: target) else { return }
        Diag.write("Mini 重新贴底：\(window.frame) → \(target)（屏 \(screen.localizedName)）")
        window.setFrame(target, display: true, animate: false)
    }
}

struct MiniFloatingWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> HostView {
        HostView(frame: .zero)
    }

    func updateNSView(_ view: HostView, context: Context) {}

    final class HostView: NSView {
        private var observers: [NSObjectProtocol] = []
        private var screenObserver: NSObjectProtocol?
        /// 正在应用配置：setFrame 触发的 didMove / didResize 同步回到这里时直接放过。
        private var applying = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyConfiguration()
            observeWindow()
            DispatchQueue.main.async { [weak self] in
                self?.applyConfiguration()
            }
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            applyConfiguration()
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
            if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        }

        private func applyConfiguration() {
            guard let window, !applying else { return }
            applying = true
            defer { applying = false }
            MiniFloatingWindow.configure(window, on: WindowScreenPolicy.preferredScreen(for: window))
        }

        private func observeWindow() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let screenObserver {
                NotificationCenter.default.removeObserver(screenObserver)
                self.screenObserver = nil
            }
            guard let window else { return }
            let names: [Notification.Name] = [
                NSWindow.didChangeScreenNotification,
                NSWindow.didMoveNotification,
                NSWindow.didResizeNotification,
                NSWindow.didBecomeKeyNotification,
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.applyConfiguration()
                    }
                }
            }
            // Dock 显隐、显示器增减会改变可见区（object 为 nil，不能挂在 window 上）。
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyConfiguration()
                }
            }
        }
    }
}
