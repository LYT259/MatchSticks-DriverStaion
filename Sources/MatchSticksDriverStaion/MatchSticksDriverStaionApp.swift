import SwiftUI
import DSCore

@main
struct MatchSticksDriverStaionApp: App {
    @State private var model = DSModel()
    @State private var shortcuts = ShortcutManager()
    @State private var updates = UpdateCenter()
    @State private var windowFlow = DriverStationWindowFlow()
    // SwiftUI 在 App.run() 阶段会安装自己的 NSApplication.delegate；在 init() 里直接赋值会被覆盖，
    // applicationShouldTerminateAfterLastWindowClosed 永远不会被调用（2026-11-29 真机验收发现）。
    // 官方做法是 NSApplicationDelegateAdaptor：SwiftUI 会把代理方法转发给它。
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate

    init() {
        if !Bundle.main.bundlePath.hasSuffix(".app") {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        // Mini 的 FIRST Driver Station 界面用随包的 Roboto / Roboto Mono；只对显式引用它们的视图生效。
        AppFonts.registerBundled()
    }

    var body: some Scene {
        Window("MatchSticks Driver Station", id: "main") {
            RootView(model: model, updates: updates, windowFlow: windowFlow)
                .frame(minWidth: 1040, minHeight: 740)
                .task {
                    shortcuts.install(model: model)
                    model.start()
                    updates.attach(model: model)
                    updates.start()
                }
                .background(WindowIdentity(identifier: DriverStationWindowPresenter.mainWindowIdentifier,
                                           onAttach: { windowFlow.noteMainWindowAttached($0) }))
                .background(WindowScreenConfigurator())
        }
        .defaultSize(width: 1180, height: 820)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        // 标准标题栏：原生 standardWindowButton（红绿灯/缩放）位置与行为，
        // 内容不自绘标题栏背景；宽横向驾驶台见 MiniConsoleBar。
        Window("Mini Driver Station", id: "mini") {
            MiniView(model: model, flow: windowFlow)
                .frame(minWidth: 768, minHeight: MiniFloatingWindow.contentHeight)
                .background(MiniFloatingWindowConfigurator())
                .background(WindowIdentity(identifier: DriverStationWindowPresenter.miniWindowIdentifier,
                                           onAttach: { windowFlow.noteMiniWindowAttached($0) }))
                // 标题栏右端：界面样式切换 + 返回完整驾驶台。不占两套官方界面的内容区。
                .background(WindowChromeAccessory {
                    MiniChromeControls(model: model, windowFlow: windowFlow)
                })
                .background(MiniWindowCloseObserver { windowFlow.send(.miniWindowClosed) })
        }
        .defaultSize(width: 1280, height: MiniFloatingWindow.contentHeight)
        .windowResizability(.contentMinSize)
    }
}

/// 连接草稿（RootView 常驻，跨页面导航保留）：应用前的一切编辑都留在这里，
/// 避免「切到别的页再回来，草稿被清空」。userEdited 标记未动过的草稿，
/// 进页时自动跟随模型（MATCHSTICKS_DRIVER_STAION_AUTO_SIM / 启动模拟器会改写连接目标）。
