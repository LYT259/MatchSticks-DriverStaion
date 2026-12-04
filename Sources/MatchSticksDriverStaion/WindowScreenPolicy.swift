import SwiftUI
import DSCore

// MARK: 验收钩子：测试窗口的落屏（MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin）
//
// 规则（AGENTS.md「工作流」，2026-11-29 定、2026-11-30 补）：会弹窗的测试默认只在本机内建屏上做，
// 不在用户工作屏（外接戴尔）上进行；MacBook 合盖、内建屏不在线时，允许在外接主屏上测试。
//
// 钩子开启时：有内建屏 → 主窗居中放进内建屏 visibleFrame，Mini 贴内建屏底部；
// 探测不到内建屏（合盖外接）→ 同样把窗口居中放进主显示器 visibleFrame、Mini 贴主显示器底部，
// 并在日志里写明是合盖回退。未设变量时全部为空操作，正常启动行为零变化。

@MainActor
enum WindowScreenPolicy {
    static let builtinValue = "builtin"

    /// 这次放置落在哪块屏（日志与脚本断言用）。
    enum Placement: Equatable {
        /// 内建屏在线：窗口放进内建屏。
        case builtIn
        /// 合盖外接、探测不到内建屏：窗口放进主显示器。
        case primaryWhileClamshell
    }

    static func isBuiltIn(_ screen: NSScreen) -> Bool {
        screen.localizedName.contains("Built-in")
    }

    /// 钩子指定的目标屏；未设钩子时为 nil。
    /// 取值 builtin：优先内建屏；列表里没有内建屏（合盖外接）时退到主显示器（列表首项）。
    static func targetScreen(environment: [String: String] = ProcessInfo.processInfo.environment,
                             screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        guard DSEnvironment.string("WINDOW_SCREEN", environment: environment) == builtinValue else { return nil }
        if let builtIn = screens.first(where: isBuiltIn) { return builtIn }
        return screens.first
    }

    /// 目标屏对应的放置方式（未设钩子或没有任何屏幕时为 nil）。
    static func placement(environment: [String: String] = ProcessInfo.processInfo.environment,
                          screens: [NSScreen] = NSScreen.screens) -> Placement? {
        guard let screen = targetScreen(environment: environment, screens: screens) else { return nil }
        return isBuiltIn(screen) ? .builtIn : .primaryWhileClamshell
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

    /// 放置结果的日志行。两种都以「测试窗口已放到」开头，脚本据此断言钩子生效。
    static func logLine(_ placement: Placement, screen: NSScreen, target: NSRect) -> String {
        let geometry = "\(screen.localizedName) (\(Int(target.minX)),\(Int(target.minY))) "
            + "\(Int(target.width))×\(Int(target.height))"
        switch placement {
        case .builtIn:
            return "测试窗口已放到内建屏：\(geometry)"
        case .primaryWhileClamshell:
            return "测试窗口已放到主显示器（合盖外接，未探测到内建屏）：\(geometry)"
        }
    }

    /// 钩子开启时把窗口放到目标屏（内建屏，或合盖时的主显示器）；返回实际落点（nil = 钩子未开）。
    @discardableResult
    static func place(_ window: NSWindow,
                      environment: [String: String] = ProcessInfo.processInfo.environment) -> NSRect? {
        guard let placement = placement(environment: environment),
              let screen = targetScreen(environment: environment) else { return nil }
        let target = centeredFrame(windowSize: window.frame.size, in: screen.visibleFrame)
        if window.frame != target {
            window.setFrame(target, display: false)
        }
        Diag.write(logLine(placement, screen: screen, target: target))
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
