import SwiftUI
import DSCore

// MARK: 验收钩子：测试窗口只落内建屏（MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin）
//
// 外接戴尔是主显示器，macOS 默认把新窗口放在那里；验收 / E2E 会弹窗、抢前台，
// 不得在用户工作屏上进行。钩子开启时把主窗居中放进内建屏 visibleFrame，Mini 贴内建屏底部。
// 未设变量时全部为空操作，正常启动行为零变化。探测不到内建屏（合盖外接模式）时
// 不猜、不改位置，只写一行日志——脚本预检会先拦住这种场景。

@MainActor
enum WindowScreenPolicy {
    static let builtinValue = "builtin"

    /// 钩子指定的目标屏；未设钩子或列表里没有内建屏时为 nil。
    static func targetScreen(environment: [String: String] = ProcessInfo.processInfo.environment,
                             screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        guard DSEnvironment.string("WINDOW_SCREEN", environment: environment) == builtinValue else { return nil }
        return screens.first { $0.localizedName.contains("Built-in") }
    }

    /// 把窗口当前尺寸居中放进 visibleFrame（比屏幕大时夹到范围内）；坐标向下取整，不出可见区。
    static func centeredFrame(windowSize: NSSize, in visible: NSRect) -> NSRect {
        let width = min(windowSize.width, visible.width)
        let height = min(windowSize.height, visible.height)
        return NSRect(x: (visible.midX - width / 2).rounded(.down),
                      y: (visible.midY - height / 2).rounded(.down),
                      width: width,
                      height: height)
    }

    /// 钩子开启时把窗口放到内建屏；返回实际落点（nil = 钩子未开或无内建屏）。
    @discardableResult
    static func place(_ window: NSWindow,
                      environment: [String: String] = ProcessInfo.processInfo.environment) -> NSRect? {
        guard DSEnvironment.string("WINDOW_SCREEN", environment: environment) == builtinValue else { return nil }
        guard let screen = targetScreen(environment: environment) else {
            Diag.write("测试窗口钩子已开启，但未探测到内建屏（合盖外接模式？），窗口保持系统默认位置")
            return nil
        }
        let target = centeredFrame(windowSize: window.frame.size, in: screen.visibleFrame)
        if window.frame != target {
            window.setFrame(target, display: false)
        }
        Diag.write("测试窗口已放到内建屏：\(screen.localizedName) "
                   + "(\(Int(target.minX)),\(Int(target.minY))) \(Int(target.width))×\(Int(target.height))")
        return target
    }

    /// Mini 贴底的目标屏：钩子优先，其次窗口当前所在屏，最后主屏。
    static func preferredScreen(for window: NSWindow) -> NSScreen? {
        targetScreen() ?? window.screen ?? NSScreen.main
    }
}

/// 挂在主窗内容上：窗口出现时应用一次放置（0 尺寸、不参与布局，同 WindowIdentity）。
struct WindowScreenConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> HostView {
        HostView(frame: .zero)
    }

    func updateNSView(_ view: HostView, context: Context) {}

    final class HostView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyConfiguration()
            DispatchQueue.main.async { [weak self] in
                self?.applyConfiguration()
            }
        }

        private func applyConfiguration() {
            guard let window else { return }
            WindowScreenPolicy.place(window)
        }
    }
}
