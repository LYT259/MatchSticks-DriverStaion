import SwiftUI
import DSCore

// MARK: - Mini Driver Station 窗口切换与刷新（2026-11-23）
//
// 纯状态决策 + 可注入执行器 + AppKit 应用层三段式：
// - DriverStationWindowFlow.decide 是纯函数（决策表可单测）；
// - DriverStationWindowFlow 持有模式，perform 闭包由视图绑定到真实窗口动作；
// - DriverStationWindowPresenter 只操作已存在的 NSWindow（orderOut 隐藏 / makeKey 恢复），
//   打开新窗口交给 SwiftUI openWindow（可注入）。
// 安全边界：切换窗口只影响呈现，不动 DSModel 控制环；Mini 关闭永远带回主窗，
// 不存在「两个窗口都没了」的状态。

// MARK: 窗口切换决策

@MainActor
@Observable
final class DriverStationWindowFlow {
    enum Mode: Equatable {
        case main
        case mini
    }

    enum Event {
        /// 主窗口工具区的「迷你驾驶台」入口被点击。
        case miniEntryTapped
        /// Mini 内的「返回完整驾驶台」控件被点击。
        case returnToMainTapped
        /// 任一驾驶界面要求打开主窗口的「权限与帮助」。
        case permissionsRequested
        /// Mini 窗口被用户关闭（红绿灯 / Cmd-W）。
        case miniWindowClosed
        /// Mini 窗口上屏（onAppear）。主窗模式下（状态恢复误开）归一回主窗；
        /// Mini 模式下完成切换——主窗此时才收起，兜底路径绝不等 Mini 上屏就藏主窗。
        case miniWindowAppeared
    }

    enum Effect: Equatable {
        case none
        /// 只显示 Mini：打开/前置 Mini，隐藏主窗（不关闭，保留全部状态）。
        case showMiniOnly
        /// 只显示主窗：恢复主窗，收起 Mini。
        case showMainOnly
    }

    private(set) var mode: Mode = .main
    private(set) var permissionsRequestPending = false

    /// 场景窗口的真实引用，由 WindowIdentity 在内容视图挂上窗口的那一刻登记。
    ///
    /// 不能靠 window.identifier 找窗口：SwiftUI 会把场景窗口的标识符写成场景 id（Mini 窗口是 "mini"），
    /// 覆盖我们写入的标识。按标识找 Mini 永远找不到，收起主窗的那一步就永远不执行
    /// （2026-11-29 真机诊断日志：切换后主窗和 Mini 同时留在屏幕上）。
    private(set) weak var attachedMiniWindow: NSWindow?
    private(set) weak var attachedMainWindow: NSWindow?

    /// 窗口效果执行器：生产绑定 DriverStationWindowPresenter，测试注入记录闭包。
    var perform: (Effect) -> Void = { _ in }

    /// 决策表（纯函数）：事件 × 当前模式 → 新模式 + 窗口效果。
    /// 过时/重复事件一律 `.none`，窗口动作不叠加。
    static func decide(_ event: Event, mode: Mode) -> (mode: Mode, effect: Effect) {
        switch (event, mode) {
        case (.miniEntryTapped, .main):
            return (.mini, .showMiniOnly)
        case (.returnToMainTapped, .mini), (.miniWindowClosed, .mini), (.permissionsRequested, .mini):
            return (.main, .showMainOnly)
        case (.miniWindowAppeared, .main):
            return (.main, .showMainOnly)
        case (.miniWindowAppeared, .mini):
            return (.mini, .showMiniOnly)
        case (.miniEntryTapped, .mini),
             (.miniWindowClosed, .main),
             (.returnToMainTapped, .main),
             (.permissionsRequested, .main):
            return (mode, .none)
        }
    }

    func send(_ event: Event) {
        if case .permissionsRequested = event { permissionsRequestPending = true }
        let decision = Self.decide(event, mode: mode)
        mode = decision.mode
        // 无效果事件不惊动执行器（重复/过时点击不叠加窗口动作）。
        if decision.effect != .none {
            perform(decision.effect)
        }
    }

    func consumePermissionsRequest() -> Bool {
        let pending = permissionsRequestPending
        permissionsRequestPending = false
        return pending
    }

    /// 主窗口的内容视图已挂上窗口。
    func noteMainWindowAttached(_ window: NSWindow) {
        attachedMainWindow = window
    }

    /// Mini 窗口已经真实存在——它的内容视图挂上了窗口。记下窗口，并在 Mini 模式下完成切换
    /// （收起主窗）。切换的收尾以这个回调为准，不依赖 onAppear 与标识符写入之间的先后。
    func noteMiniWindowAttached(_ window: NSWindow) {
        attachedMiniWindow = window
        guard mode == .mini else { return }
        perform(.showMiniOnly)
    }

    /// 带验收钩子的实例接管了「重新打开」之后，SwiftUI 不再替它还原窗口（#619）：没有可见窗口时把
    /// Mini（Mini 模式下主窗是有意收起的）带回屏幕，没有 Mini 就带回主窗口，不留一个没有窗口却在运行的实例。
    /// show 可注入，测试不真的上屏。
    func restoreVisibleWindowForReopen(show: @MainActor (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) }) {
        if let mini = attachedMiniWindow {
            show(mini)
        } else if let main = attachedMainWindow {
            show(main)
        }
    }
}

// MARK: AppKit 应用层

@MainActor
enum DriverStationWindowPresenter {
    static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("MatchSticksDriverStaion.main-window")
    static let miniWindowIdentifier = NSUserInterfaceItemIdentifier("MatchSticksDriverStaion.mini-window")

    /// 主窗收起前的位置。SwiftUI 重新显示场景窗口时会把它放回自己的默认位置，
    /// 用户拖动或缩放过的主窗从 Mini 返回时就会跳位——恢复时按记下的 frame 原位放回。
    private static weak var hiddenMain: NSWindow?
    private static var hiddenMainFrame: NSRect = .zero

    /// 把窗口效果落到真实 NSWindow 上。窗口优先用登记的真实引用（knownMini / knownMain），
    /// 没有登记时才按标识符找。openMini/openMain 只在目标窗口尚不存在时兜底调用
    /// （SwiftUI openWindow 可注入；隐藏过的窗口始终存在，走 makeKey/orderOut）。
    static func apply(_ effect: DriverStationWindowFlow.Effect,
                      openMini: () -> Void,
                      openMain: () -> Void = {},
                      knownMini: NSWindow? = nil,
                      knownMain: NSWindow? = nil) {
        switch effect {
        case .none:
            break
        case .showMiniOnly:
            if let mini = knownMini ?? window(miniWindowIdentifier) {
                mini.makeKeyAndOrderFront(nil)
                let main = knownMain ?? window(mainWindowIdentifier)
                if let main {
                    hiddenMain = main
                    hiddenMainFrame = main.frame
                    main.orderOut(nil)
                }
                Diag.write("窗口切换：只显示 Mini（mini \(mini.frame)，主窗\(main == nil ? "未登记、未收起" : "已收起")）")
            } else {
                // Mini 窗口还不存在：请求 openWindow 重建。此刻绝不隐藏主窗——绝不能先隐藏主窗后无窗；
                // Mini 窗口挂上之后由 noteMiniWindowAttached 完成切换（收起主窗）。
                Diag.write("窗口切换：Mini 窗口不存在，请求重建（现有窗口标识：\(windowIdentifiers)）")
                openMini()
            }
        case .showMainOnly:
            if let main = knownMain ?? window(mainWindowIdentifier) {
                let shownAt = main.frame
                main.makeKeyAndOrderFront(nil)
                restoreHiddenFrame(of: main)
                Diag.write("窗口切换：只显示主窗（显示于 \(shownAt)\(hiddenMainFrame == .zero ? "" : "，原位 \(hiddenMainFrame)")）")
            } else {
                Diag.write("窗口切换：主窗不存在，请求重建（现有窗口标识：\(windowIdentifiers)）")
                openMain()
            }
            (knownMini ?? window(miniWindowIdentifier))?.orderOut(nil)
        }
    }

    /// 把主窗放回收起前的 frame。SwiftUI 在重新显示的那一刻才改位置，所以当轮先放一次、下一轮再核对一次。
    private static func restoreHiddenFrame(of main: NSWindow) {
        guard hiddenMain === main, hiddenMainFrame != .zero else { return }
        let target = hiddenMainFrame
        hiddenMain = nil
        hiddenMainFrame = .zero
        guard main.frame != target else { return }
        main.setFrame(target, display: true)
        Diag.write("主窗原位恢复：\(main.frame) → \(target)")
        DispatchQueue.main.async { @MainActor in
            guard main.frame != target else { return }
            main.setFrame(target, display: true)
            Diag.write("主窗原位恢复（第二轮）：\(main.frame) → \(target)")
        }
    }

    static func window(_ identifier: NSUserInterfaceItemIdentifier) -> NSWindow? {
        NSApp.windows.first { $0.identifier == identifier }
    }

    /// 诊断用：当前所有窗口的标识符与可见性。
    private static var windowIdentifiers: String {
        NSApp.windows.map { "\($0.identifier?.rawValue ?? "nil")\($0.isVisible ? "" : "(hidden)")" }
            .joined(separator: ", ")
    }
}

// MARK: 窗口标识与关闭监听（挂场景内容，0 尺寸、不参与布局）

/// 挂在场景内容上：内容视图挂上窗口时把真实窗口交给 onAttach，并（尽力）写入稳定标识符。
struct WindowIdentity: NSViewRepresentable {
    let identifier: NSUserInterfaceItemIdentifier
    /// 内容视图挂上窗口之后调用，带上宿主窗口。推到主队列下一轮执行，不在 SwiftUI 的视图更新里改窗口。
    var onAttach: (@MainActor (NSWindow) -> Void)? = nil

    func makeNSView(context: Context) -> IdentityView {
        let view = IdentityView(frame: .zero)
        view.windowIdentifier = identifier
        view.onAttach = onAttach
        return view
    }

    func updateNSView(_ view: IdentityView, context: Context) {
        view.windowIdentifier = identifier
        view.onAttach = onAttach
    }

    final class IdentityView: NSView {
        var windowIdentifier: NSUserInterfaceItemIdentifier? {
            didSet { applyIfNeeded() }
        }
        var onAttach: (@MainActor (NSWindow) -> Void)? {
            didSet { applyIfNeeded() }
        }
        private weak var attachedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyIfNeeded()
        }

        private func applyIfNeeded() {
            guard let windowIdentifier, let window else { return }
            window.identifier = windowIdentifier
            // 同一个窗口只回调一次；视图被挪到新窗口（场景窗口被重建）时再回调。
            guard attachedWindow !== window else { return }
            attachedWindow = window
            guard let onAttach else { return }
            DispatchQueue.main.async { @MainActor in onAttach(window) }
        }
    }
}

/// 监听宿主窗口关闭（红绿灯 / Cmd-W），把事件送进窗口流——主窗必须回来。
struct MiniWindowCloseObserver: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> CloseObservingView {
        let view = CloseObservingView(frame: .zero)
        view.onClose = onClose
        return view
    }

    func updateNSView(_ view: CloseObservingView, context: Context) {
        view.onClose = onClose
    }

    final class CloseObservingView: NSView {
        var onClose: (() -> Void)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                self?.onClose?()
            }
        }
    }
}

// MARK: 机器人刷新反馈

/// 刷新按钮的反馈状态：点击执行真实刷新动作（action 返回是否接受），
/// 动作被接受才旋转；旋转在通信状态变化时提前结束，最迟 maxSpinInterval 结束，
/// 可随时再次触发（generation 递增驱动视图动画重启）。
/// 时钟可注入（测试无定时器依赖）；生产由视图的 .task(id:) 推进超时。
@MainActor
@Observable
final class RobotRefreshFlow {
    /// 旋转最长持续时长：搜索窗口一轮足够看清，又不至于卡死反馈。
    static let maxSpinInterval: TimeInterval = 2.0

    private(set) var isRefreshing = false
    private(set) var generation = 0
    private var startedAt: Date?
    private let clock: () -> Date
    private var action: () -> Bool

    init(clock: @escaping () -> Date = Date.init, action: @escaping () -> Bool = { true }) {
        self.clock = clock
        self.action = action
    }

    /// 绑定真实刷新动作（MiniView onAppear 时指向 model.refreshRobotConnection()）。
    func bindAction(_ action: @escaping () -> Bool) {
        self.action = action
    }

    /// 用户点击：动作被拒绝（如已连接）时不旋转——视觉反馈不允许脱离真实动作。
    func request() {
        let accepted = action()
        generation += 1
        if accepted {
            startedAt = clock()
            isRefreshing = true
        } else {
            startedAt = nil
            isRefreshing = false
        }
    }

    /// 超时收尾：由视图的 .task(id: generation) 在睡眠 maxSpinInterval 后调用；
    /// 注入时钟的测试直接推进 now 后调用。
    func settle() {
        guard isRefreshing, let beginAt = startedAt else { return }
        if clock().timeIntervalSince(beginAt) >= Self.maxSpinInterval {
            isRefreshing = false
            startedAt = nil
        }
    }

    /// 机器人通信状态变化（搜索 → 连接等）：搜索有了结果，旋转提前结束。
    func noteCommStateChange() {
        guard isRefreshing else { return }
        isRefreshing = false
        startedAt = nil
    }
}
