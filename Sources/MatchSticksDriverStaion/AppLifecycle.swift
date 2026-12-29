import AppKit

final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    /// 人在 Dock 点图标 / 访达双击已在运行的应用时被 AppKit 调用（「重新打开」）。
    /// 只有带验收钩子的实例才接到 AcceptanceInstanceContext：据此提示可「以正常模式重开」（#619）。
    /// nil = 不处理，SwiftUI 的代理转发走它自己的默认分支，正常启动的实例行为不变。
    var reopenHandler: ((_ hasVisibleWindows: Bool) -> Void)?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopenHandler?(flag)
        return true
    }

    /// SwiftUI 只在自己的代理「不响应」某个可选方法时才执行默认实现。没接处理器时对「重新打开」报不响应，
    /// 带钩子的实例才接管；不要在这里加别的分支。
    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(NSApplicationDelegate.applicationShouldHandleReopen(_:hasVisibleWindows:)) {
            return reopenHandler != nil
        }
        return super.responds(to: selector)
    }
}
