import SwiftUI
import AppKit

// MARK: - 窗口右上角的标题栏附属区
//
// 把一组 SwiftUI 控件装进宿主窗口标题栏的右端：NSTitlebarAccessoryViewController，
// layoutAttribute = .right。不用 SwiftUI 工具栏——它的 .primaryAction / .confirmationAction
// 在当前 macOS 的非全屏窗口里都排到最左边、紧挨红绿灯，横跨侧栏与内容之间的竖线
// （2026-11-29 真机截图复现）。标题栏是窗口自己的区域，这组控件不占内容区，
// 全屏与非全屏位置一致。

struct WindowChromeAccessory<Controls: View>: NSViewRepresentable {
    @ViewBuilder let controls: () -> Controls

    func makeNSView(context: Context) -> ChromeAccessoryView<Controls> {
        ChromeAccessoryView(rootView: controls())
    }

    func updateNSView(_ view: ChromeAccessoryView<Controls>, context: Context) {
        view.hostingView.rootView = controls()
    }

    static func dismantleNSView(_ view: ChromeAccessoryView<Controls>, coordinator: ()) {
        view.detach()
    }
}

/// 零尺寸探针：挂到窗口上时把 SwiftUI 控件加进标题栏右端；离开窗口时移除。
@MainActor
final class ChromeAccessoryView<Content: View>: NSView {
    let hostingView: NSHostingView<Content>
    private(set) var controller: NSTitlebarAccessoryViewController?

    init(rootView: Content) {
        hostingView = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 离屏基准截图（UiReferenceSnapshots）没有标题栏可挂：跳过附属视图，避免离屏布局阶段崩溃。
        if ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"] == "1" { return }
        detach()
        guard let window else { return }
        attach(to: window)
    }

    /// 立即把控件装进指定窗口的标题栏右端（测试可直接调用，不必经过 SwiftUI）。
    func attach(to window: NSWindow) {
        detach()
        // 标题栏附属视图按自身 frame 高度摆放；先给它内容的完整尺寸，避免被压进系统标题栏时裁掉。
        let fitting = hostingView.fittingSize
        hostingView.frame = NSRect(origin: .zero, size: fitting)
        let controller = NSTitlebarAccessoryViewController()
        controller.view = hostingView
        controller.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(controller)
        self.controller = controller
        Diag.write("窗口右上角操作区已装进标题栏（\(Int(fitting.width))×\(Int(fitting.height)) pt）")
    }

    func detach() {
        guard let controller else { return }
        self.controller = nil
        let window = controller.view.window ?? hostingView.window
        guard let window else { return }
        let controllers = window.titlebarAccessoryViewControllers
        if let index = controllers.firstIndex(where: { $0 === controller }) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
