import AppKit
import SwiftUI
import DSCore

/// UI 基准截图：把真实 RootView 在受控模型状态下离屏渲染为 PNG，作为 Tauri 前端「像素级一致」验收的基准。
/// 用法：`.build/MatchSticksDriverStaionUIStateTests --ui-reference <输出目录>`
/// 产物：`<page>-<state>-<light|dark>@2x.png`，内容区 1100×720（与 Tauri 窗口内容尺寸一致），scale 2。
/// 离屏截图窗口：backingScaleFactor 固定 2，保证任何显示器配置下都出 2x 基准图。
private final class UiReferenceWindow: NSWindow {
    override var backingScaleFactor: CGFloat { 2 }
}

enum UiReferenceSnapshots {
    static let size = CGSize(width: 1100, height: 720)

    struct State: Sendable {
        let name: String
        let apply: @MainActor (DSModel) -> Void
    }

    static let states: [State] = [
        State(name: "disconnected") { model in
            model.teamNumber = 0
            model.commState = .idle
        },
        State(name: "connected") { model in
            model.teamNumber = 1234
            model.commState = .connected(host: "10.12.34.2")
            model.robotTrace.hasRobotCode = true
            model.robotStatus = RobotStatus()
            model.batteryVolts = 12.42
        },
        State(name: "enabled") { model in
            model.teamNumber = 1234
            model.commState = .connected(host: "10.12.34.2")
            model.robotTrace.hasRobotCode = true
            model.batteryVolts = 12.31
            model.setEnabled(true)
        },
        State(name: "estop") { model in
            model.teamNumber = 1234
            model.commState = .connected(host: "10.12.34.2")
            model.robotTrace.hasRobotCode = true
            model.batteryVolts = 12.31
            model.triggerEstop()
        },
        State(name: "practice") { model in
            model.teamNumber = 1234
            model.commState = .connected(host: "10.12.34.2")
            model.robotTrace.hasRobotCode = true
            model.batteryVolts = 12.2
            model.setEnabled(true)
            model.practicePhase = .teleoperated
            model.practiceRemaining = 63.4
        },
    ]

    static let pages: [(id: String, page: RootView.Page)] = [
        ("operation", .operation), ("ai", .ai), ("setup", .setup), ("joysticks", .usb), ("mac", .mac),
        ("robot", .robot), ("camera", .camera), ("messages", .messages), ("permissions", .permissions), ("settings", .settings),
    ]

    /// 离屏渲染真实 RootView：ImageRenderer 不渲染 ScrollView 内容，必须用 hosting view 的绘制路径。
    /// 输出位图固定 2200×1440（1100×720 的 2 倍），并在 2x 缩放的图形上下文里绘制，
    /// 所以内建 Retina 屏不在线（合盖或外接 1x 显示器）时基准图仍与真机一致。
    /// 每张图的模型用自己的隔离 suite，经 TestSettingsSuite 登记（#387）：渲染完就删，名字留在登记里，
    /// 退出前 main.swift 的 finish() 还会复核一次。以前是固定名字的裸 UserDefaults 再 removePersistentDomain，
    /// 键清了、plist 留在 ~/Library/Preferences（2026-12-21 积到 135 个）。
    @MainActor
    static func render(into directory: URL) -> (written: Int, failed: [String]) {
        setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", "1", 1)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var written = 0
        var failed: [String] = []
        let icons = URL(fileURLWithPath: "Sources/MatchSticksDriverStaion/Resources/AppIcons")
        for state in states {
            for page in pages {
                for appearance in [ColorScheme.light, .dark] {
                    let settings = TestSettingsSuite.make("org.ghfrc.driverstation.test.uireference")
                    let model = DSModel(settingsDefaults: settings.defaults, persistenceEnabled: true) { center in
                        center.artworkLoader = { name in NSImage(contentsOf: icons.appendingPathComponent("\(name).png")) }
                        center.applier = { _ in }
                    }
                    state.apply(model)
                    let view = RootView(model: model, updates: UpdateCenter(), windowFlow: DriverStationWindowFlow(), initialPage: page.page)
                        .environment(\.colorScheme, appearance)
                    let hosting = NSHostingView(rootView: view)
                    hosting.sizingOptions = []
                    hosting.frame = NSRect(origin: .zero, size: size)
                    // 强制 2x 后备缩放：内建 Retina 屏不在线（合盖 / 外接 1x 显示器）时也要出 @2x 基准图。
                    let window = UiReferenceWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
                    window.contentView = hosting
                    window.layoutIfNeeded()
                    hosting.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                    hosting.layoutSubtreeIfNeeded()
                    let name = "\(page.id)-\(state.name)-\(appearance == .light ? "light" : "dark")@2x.png"
                    // UI_REFERENCE_FILTER=<前缀>：只渲染名字以此开头的截图（调试单张用）。
                    if let filter = ProcessInfo.processInfo.environment["UI_REFERENCE_FILTER"], !name.hasPrefix(filter) {
                        window.close(); settings.delete(); continue
                    }
                    // 用显式 2x 位图：不依赖任何真实显示器的 backingScaleFactor（合盖 / 外接 1x 也出 @2x）。
                    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
                        failed.append("\(name): no bitmap rep"); window.close(); settings.delete(); continue
                    }
                    // 在 2x 缩放的图形上下文里直接绘制：位图像素数固定 2200×1440，不依赖显示器缩放。
                    NSGraphicsContext.saveGraphicsState()
                    let context = NSGraphicsContext(bitmapImageRep: rep)
                    NSGraphicsContext.current = context
                    context?.cgContext.scaleBy(x: 2, y: 2)
                    hosting.displayIgnoringOpacity(hosting.bounds, in: context!)
                    NSGraphicsContext.restoreGraphicsState()
                    guard let png = rep.representation(using: .png, properties: [:]) else {
                        failed.append("\(name): png encode failed"); window.close(); settings.delete(); continue
                    }
                    do {
                        try png.write(to: directory.appendingPathComponent(name))
                        written += 1
                    } catch {
                        failed.append("\(name): \(error.localizedDescription)")
                    }
                    window.close()
                    settings.delete()
                }
            }
        }
        return (written, failed)
    }
}
