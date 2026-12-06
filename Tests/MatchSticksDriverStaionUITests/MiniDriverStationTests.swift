import AppKit
import SwiftUI
import DSCore

// MARK: Mini Driver Station（2026-11-23）行为测试
//
// 覆盖：① 窗口声明守卫（标准标题栏、原生红绿灯位置、宽默认尺寸、可调窗口）；
// ② 主窗口工具区入口位置（trailing 工具区，不压侧栏分割线）；
// ③ 宽横向驾驶台真实渲染几何（安全控件同一横带、延伸至右缘）；
// ④ 窗口切换决策与永不无窗保证（纯状态 + 真实 NSWindow 应用层 + 真实 willClose 事件）；
// ⑤ 机器人刷新反馈（真模型动作 + 旋转状态可结束/可再次触发/拒绝不空转）。

@MainActor
func miniDriverStationTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    func source(_ relativePath: String) -> String {
        (try? String(contentsOf: repositoryRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }
    let appSource = source("Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift")
    let miniSource = source("Sources/MatchSticksDriverStaion/Views/MiniView.swift")
    let settingsSource = source("Sources/MatchSticksDriverStaion/Views/SettingsView.swift")
    let operationSource = source("Sources/MatchSticksDriverStaion/Views/OperationView.swift")
    check(!appSource.isEmpty && !miniSource.isEmpty,
          "mini driver station tests load their source fixtures")

    check(appSource.contains("onChange(of: windowFlow.permissionsRequestPending)") &&
              appSource.contains("consumePermissionsRequest()") &&
              appSource.contains("selection = .permissions"),
          "RootView presents and consumes permission navigation even after recreating the main window")
    check(appSource.contains("SafetyControlBar(model: model, openPermissions:") &&
              appSource.contains("OperationView(model: model, openPermissions:") &&
              appSource.contains(".help(model.enableActionExplanation)"),
          "the main safety controls expose the real gate reason and a permission-help route")
    check(operationSource.contains("MiniEnableGateNotice") &&
              operationSource.contains(".disabled(!model.canStartPractice)") &&
              operationSource.contains(".help(model.canStartPractice ? tr(\"开始练习赛\") : model.practiceStartRefusal)"),
          "Practice presents the same refusal as Enable beside its start button and disables it for every gated condition")
    check(miniSource.contains("struct MiniEnableGateNotice") &&
              miniSource.contains(".fixedSize(horizontal: false, vertical: true)") &&
              miniSource.contains("var openPermissions: () -> Void = {}") &&
              miniSource.contains(".help(model.enableActionExplanation)"),
          "the shared Mini controls provide full-length gate guidance and a permission-help action")

    let styleSuiteName = TestSettingsSuite.register("org.ghfrc.driverstation.test.uitests.mini-style")
    let styleDefaults = UserDefaults(suiteName: styleSuiteName)!
    let styleModel = DSModel(settingsDefaults: styleDefaults, persistenceEnabled: true)
    check(styleModel.miniReferenceStyle == .niClassic,
          "Mini reference defaults to the NI-built FRC Driver Station")
    styleModel.miniReferenceStyle = .firstModern
    check(styleDefaults.string(forKey: "matchsticks.miniReferenceStyle") == "firstModern",
          "selecting FIRST Driver Station persists immediately under the unchanged firstModern value")
    let restoredStyleModel = DSModel(settingsDefaults: styleDefaults, persistenceEnabled: true)
    restoredStyleModel.loadPersistedSettings()
    check(restoredStyleModel.miniReferenceStyle == .firstModern,
          "FIRST Driver Station survives a settings restore")
    styleDefaults.set("not-a-real-style", forKey: "matchsticks.miniReferenceStyle")
    let invalidStyleModel = DSModel(settingsDefaults: styleDefaults, persistenceEnabled: true)
    invalidStyleModel.loadPersistedSettings()
    check(invalidStyleModel.miniReferenceStyle == .niClassic,
          "invalid persisted style falls back to the FRC Driver Station")
    TestSettingsSuite.delete(styleSuiteName)
    // 显示名用官方产品名；持久化值（rawValue）不随显示名改，老设置原样读回。
    check(MiniReferenceStyle.niClassic.displayName == "FRC Driver Station" &&
          MiniReferenceStyle.firstModern.displayName == "FIRST Driver Station" &&
          MiniReferenceStyle.niClassic.rawValue == "niClassic" &&
          MiniReferenceStyle.firstModern.rawValue == "firstModern",
          "Mini reference display names are the official product names with unchanged persisted values")
    check(settingsSource.contains("$model.miniReferenceStyle") &&
          settingsSource.contains("label: $0.displayName"),
          "Settings exposes the Mini UI reference options by their display names")
    check(!settingsSource.contains("NI Classic") && !settingsSource.contains("FIRST Modern"),
          "Settings no longer shows the retired NI Classic / FIRST Modern names")

    let niSource = source("Sources/MatchSticksDriverStaion/Views/MiniNIClassicView.swift")
    check(niSource.components(separatedBy: "MiniEnableGateNotice(model: model").count == 3 &&
              niSource.contains("MiniSafetyControls(model: model)"),
          "both the full and compact NI Mini layouts show the gate explanation without one-line truncation")
    let firstSource = source("Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSMainPage.swift")
        + source("Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDriverStationView.swift")
    let niImplementation = niSource + miniSource
    let firstImplementation = firstSource + miniSource
    check(["macStatus.batteryPercent", "macStatus.systemCPUPercent", "enabledElapsed",
           "robotStatus", "joystickSlots", "alliance"].allSatisfy(niImplementation.contains),
          "the FRC Driver Station reference exposes real Team/status lights/enabled time/PC metrics and Alliance")
    check(["batteryHistory", "Canvas", "model.mode", "model.alliance", "model.teamNumber",
           "model.commState", "model.joystickSlots"].allSatisfy(firstImplementation.contains),
          "the FIRST Driver Station reference exposes real mode, Alliance, Team/IP, link lights and live battery history")

    // ===== ① 窗口声明：标准标题栏（原生 standardWindowButton 位置与行为，无自绘背景）=====
    let miniScene = String(appSource.slice(from: "Window(\"Mini Driver Station\"", to: "struct RootView"))
    check(!miniScene.isEmpty, "mini window scene declaration can be located")
    check(!miniScene.contains(".windowStyle(.hiddenTitleBar)"),
          "mini window uses the standard title bar instead of hiding it behind a custom background")
    check(!miniSource.contains("WindowTitleSync") && !miniSource.contains("window?.title ="),
          "mini window title comes from the native scene title, not an in-content overlay hack")
    check(!miniSource.contains("frame(width: 420)"),
          "mini content drops the fixed 420-point portrait-ish width")

    // ===== ② 宽横向驾驶台尺寸：默认宽、可自由放宽（参考 FRC Driver Station 驾驶台）=====
    if let sizeRange = miniScene.range(of: "defaultSize(width: ") {
        let tail = String(miniScene[sizeRange.upperBound...])
        let width = Int(tail.prefix { $0.isNumber }) ?? 0
        check(width >= 768,
              "mini window default width fits the full safety strip (≥768, got \(width))")
        check(miniScene.contains(".frame(minWidth: 768,"),
              "mini scene minimum width cannot restore to a clipped 560-point window")
        check(miniSource.contains(".frame(minWidth: 768,"),
              "mini content minimum width keeps every safety control inside the window")
    } else {
        check(false, "mini window declares a default size")
    }
    check(miniScene.contains(".windowResizability(.contentMinSize)"),
          "mini window stays resizable above its content minimum instead of locking content size")

    // ===== ③ 主窗口入口位置：标题栏右端（窗口右上角），不再用 SwiftUI 工具栏 =====
    // 2026-11-29 真机截图：.confirmationAction 的工具栏项在非全屏窗口里排到最左边、紧挨红绿灯，
    // 横跨侧栏与内容之间的竖线。标题栏附属视图（layoutAttribute = .right）位置不随窗口宽度变。
    check(!appSource.contains(".toolbar {") && !appSource.contains("ToolbarItem(placement:") &&
          !appSource.contains(".windowToolbarStyle("),
          "the main window no longer places its actions in a SwiftUI toolbar, whose items land at the leading edge")
    check(appSource.contains(".background(WindowChromeAccessory {") &&
              appSource.contains("WindowChromeControls(windowFlow: windowFlow, updates: updates)"),
          "the mini entry / update badge / Star are mounted as the title bar's right-end accessory")
    windowChromeAccessoryTests(check)

    // ===== ③b 窗口重入（审查修复）：共享 flow 绑定必须保留真实 openMini 兜底 =====
    check(miniSource.contains("openMini: { openWindow(id: \"mini\") }"),
          "MiniView keeps the real openWindow(id: \"mini\") fallback in its flow binding")
    check(!miniSource.contains("openMini: {}"),
          "MiniView never overwrites the shared flow binding with an empty mini opener")

    // ===== ④ 真实渲染几何：宽横向布局 =====
    miniDriverStationRenderTests(check)
    miniReferenceStyleRenderTests(check)
    miniNarrowReferenceStyleRenderTests(check)

    // ===== ⑤ 窗口切换决策（纯状态，可注入）=====
    miniDriverStationWindowFlowTests(check)

    // ===== ⑤b Mini 窗口挂载回调：切换到 Mini 的收尾以它为准 =====
    miniWindowAttachHandoffTests(check)

    // ===== ⑥ 真实 NSWindow 应用层：隐藏/恢复/关闭事件（永不无窗）=====
    miniDriverStationPresenterTests(check)
    miniFloatingWindowTests(check)

    // ===== ⑦ 刷新反馈与模型动作 =====
    miniDriverStationRefreshTests(check)
}

// MARK: - 渲染几何（真实 ImageRenderer 位图采样）
//
// 直接渲染布局内核 MiniConsoleBar（不含 @ObservedObject 语言壳——那会让
// ImageRenderer 整块退化为占位图，见 2026-11-23 排查）。
@MainActor
private func miniDriverStationRenderTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let width = 768, height = 220
    let previousAppearance = NSApplication.shared.appearance
    NSApplication.shared.appearance = NSAppearance(named: .aqua)
    defer { NSApplication.shared.appearance = previousAppearance }
    let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.mini").defaults,
                        persistenceEnabled: false)
    let bar = MiniConsoleBar(model: model, flow: DriverStationWindowFlow(), refresh: RobotRefreshFlow())
        .frame(width: CGFloat(width), height: CGFloat(height))
    let renderer = ImageRenderer(content: bar)
    renderer.scale = 1
    guard let image = renderer.nsImage,
          let data = image.tiffRepresentation,
          let bitmap = NSBitmapImageRep(data: data) else {
        check(false, "mini console renders into a \(width)×\(height) bitmap")
        return
    }
    check(bitmap.pixelsWide == width && bitmap.pixelsHigh == height,
          "mini console fills the wide landscape frame it is given")

    var greenMinX = width, greenMaxX = 0, greenMinY = height, greenMaxY = 0
    var redMinX = width, redMaxX = 0, redMinY = height, redMaxY = 0
    var sawGreen = false, sawRed = false
    for x in stride(from: 0, to: width, by: 2) {
        for y in stride(from: 0, to: height, by: 2) {
            guard let c = bitmap.colorAt(x: x, y: y) else { continue }
            let r = c.redComponent, g = c.greenComponent, b = c.blueComponent
            if g > 0.55 && g > r + 0.12 && g > b + 0.12 {
                sawGreen = true
                greenMinX = min(greenMinX, x); greenMaxX = max(greenMaxX, x)
                greenMinY = min(greenMinY, y); greenMaxY = max(greenMaxY, y)
            } else if r > 0.8 && r > g + 0.15 && r > b + 0.15 {
                sawRed = true
                redMinX = min(redMinX, x); redMaxX = max(redMaxX, x)
                redMinY = min(redMinY, y); redMaxY = max(redMaxY, y)
            }
        }
    }
    check(sawGreen && sawRed, "mini console renders the Enable (green) and E-Stop (red) safety controls")
    guard sawGreen, sawRed else { return }
    let greenCenterY = Double(greenMinY + greenMaxY) / 2
    let redCenterY = Double(redMinY + redMaxY) / 2
    check(abs(greenCenterY - redCenterY) <= 10,
          "safety controls share one horizontal band (FRC-style landscape console), Δy=\(abs(greenCenterY - redCenterY))")
    let controlsMaxX = max(greenMaxX, redMaxX)
    check(Double(controlsMaxX) >= Double(width) * 0.8,
          "safety controls reach into the right region of the wide console (maxX=\(controlsMaxX))")
    check(redMaxX < width - 16,
          "E-Stop remains fully inside the console instead of clipped at the right edge (maxX=\(redMaxX))")
}

/// 真实离屏窗口 1x 渲染 MiniConsoleBar（FIRST Driver Station 页里有 TimelineView，ImageRenderer 渲染不出来）。
@MainActor
private func renderedMiniConsole<V: View>(_ view: V, width: Int, height: Int) -> NSBitmapImageRep? {
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
                          styleMask: [], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .aqua)
    let hosting = NSHostingView(rootView: view)
    window.contentView = hosting
    window.orderFront(nil)
    hosting.layoutSubtreeIfNeeded()
    window.layoutIfNeeded()
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else {
        window.orderOut(nil)
        window.close()
        return nil
    }
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    hosting.cacheDisplay(in: NSRect(x: 0, y: 0, width: width, height: height), to: rep)
    NSGraphicsContext.current = nil
    NSGraphicsContext.restoreGraphicsState()
    window.orderOut(nil)
    window.close()
    return rep
}

private struct MiniConsolePixels {
    var sawGreen = false
    var sawRed = false
    var sawAccent = false      // #AA1111：FIRST 图标栏选中块 / Match 格
    var sawDisable = false     // #8B0000：FIRST 未使能的 Disable 键
    var sawRailGray = false    // #555555：FIRST 图标栏未选中块
    var redMaxX = 0
    var railGrayMaxX = 0

    @MainActor
    init(bitmap: NSBitmapImageRep, width: Int, height: Int) {
        for x in stride(from: 0, to: width, by: 2) {
            for y in stride(from: 0, to: height, by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                let r = Double(color.redComponent), g = Double(color.greenComponent), b = Double(color.blueComponent)
                if g > 0.55 && g > r + 0.12 && g > b + 0.12 { sawGreen = true }
                if r > 0.8 && r > g + 0.15 && r > b + 0.15 {
                    sawRed = true
                    redMaxX = max(redMaxX, x)
                }
                if abs(r - 0xAA / 255) < 0.03 && abs(g - 0x11 / 255) < 0.03 && abs(b - 0x11 / 255) < 0.03 { sawAccent = true }
                if abs(r - 0x8B / 255) < 0.03 && g < 0.03 && b < 0.03 { sawDisable = true }
                if abs(r - 0x55 / 255) < 0.02 && abs(g - 0x55 / 255) < 0.02 && abs(b - 0x55 / 255) < 0.02 {
                    sawRailGray = true
                    railGrayMaxX = max(railGrayMaxX, x)
                }
            }
        }
    }
}

@MainActor
private func miniReferenceStyleRenderTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let width = 1100, height = 200
    for style in MiniReferenceStyle.allCases {
        let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.mini-style-render").defaults,
                            persistenceEnabled: false)
        model.miniReferenceStyle = style
        model.teamNumber = 8810
        model.commState = .connected(host: "10.88.10.2")
        model.batteryVolts = 12.25
        model.batteryHistory = [11.8, 12.1, 12.25]
        guard let bitmap = renderedMiniConsole(MiniConsoleBar(model: model, flow: DriverStationWindowFlow(),
                                                               refresh: RobotRefreshFlow())
                                                .frame(width: CGFloat(width), height: CGFloat(height)),
                                               width: width, height: height) else {
            check(false, "\(style.rawValue) renders into a \(width)×\(height) bitmap")
            continue
        }
        let pixels = MiniConsolePixels(bitmap: bitmap, width: width, height: height)
        switch style {
        case .niClassic:
            check(pixels.sawGreen && pixels.sawRed,
                  "the FRC Driver Station style renders the real Enable and E-Stop safety controls")
            check(pixels.redMaxX < width - 16,
                  "the FRC Driver Station style keeps E-Stop inside the 200pt bottom-window content (redMaxX=\(pixels.redMaxX), width=\(width))")
        case .firstModern:
            // 已连接但未使能：状态条红（手柄未接）、图标栏选中块与 Match 格 #AA1111、Disable 键暗红 #8B0000。
            check(pixels.sawRed && pixels.sawAccent && pixels.sawDisable && pixels.sawRailGray,
                  "the FIRST Driver Station style renders status bars, the selected rail tile and the Disable safety control in the official colors")
            check(pixels.railGrayMaxX > width - 60 && pixels.railGrayMaxX < width,
                  "the FIRST Driver Station style keeps the right rail inside the window (railGrayMaxX=\(pixels.railGrayMaxX), width=\(width))")
        }
    }
}

@MainActor
private func miniNarrowReferenceStyleRenderTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let width = 736, height = 200
    for style in MiniReferenceStyle.allCases {
        let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.mini-narrow").defaults,
                            persistenceEnabled: false)
        model.miniReferenceStyle = style
        guard let bitmap = renderedMiniConsole(MiniConsoleBar(model: model, flow: DriverStationWindowFlow(),
                                                               refresh: RobotRefreshFlow())
                                                .frame(width: CGFloat(width), height: CGFloat(height)),
                                               width: width, height: height) else {
            check(false, "\(style.rawValue) renders at the 736pt narrow-screen width")
            continue
        }
        let pixels = MiniConsolePixels(bitmap: bitmap, width: width, height: height)
        switch style {
        case .niClassic:
            // NI：未连接时 Enable 置灰，红色来自 E-Stop；这里只断言安全控件没有窄到看不见、也没被右缘裁掉。
            check(pixels.sawRed && pixels.redMaxX < width - 8,
                  "the FRC Driver Station style keeps its safety controls unclipped at 736pt (redMaxX=\(pixels.redMaxX))")
        case .firstModern:
            // FIRST 的整页比 736 宽：等比缩到窗口里，右侧图标栏仍完整落在窗口内。
            check(pixels.sawAccent && pixels.sawRailGray && pixels.sawDisable,
                  "the FIRST Driver Station style scales the page down at 736pt and keeps its safety control")
            check(pixels.railGrayMaxX > width - 90 && pixels.railGrayMaxX < width,
                  "the FIRST Driver Station style keeps the right rail inside a 736pt window (railGrayMaxX=\(pixels.railGrayMaxX))")
        }
    }
}

@MainActor
private func miniFloatingWindowTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let screen = NSScreen.main ?? NSScreen.screens.first else {
        check(false, "floating-window tests have a real screen")
        return
    }
    let visible = screen.visibleFrame
    // 贴底整幅：横向占满可见区（从最左到最右），高度 = 200pt 内容 + 标题栏，贴可见区底边。
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    let titleBarHeight = window.frame.height - window.contentRect(forFrameRect: window.frame).height
    let expected = MiniFloatingWindow.bottomFrame(for: screen, titleBarHeight: titleBarHeight)
    check(titleBarHeight > 0 && expected.height == MiniFloatingWindow.contentHeight + titleBarHeight,
          "Mini keeps a 200pt content area on top of its title bar (title bar \(titleBarHeight)pt)")
    check(expected.minX == visible.minX && expected.width == visible.width,
          "Mini spans the full visible width of the screen, from the left edge to the right edge")
    check(expected.minY == visible.minY && expected.maxY <= visible.maxY,
          "Mini sits on the bottom edge of the visible area, above the Dock")
    check(MiniFloatingWindow.bottomFrame(for: screen, titleBarHeight: 0).height == MiniFloatingWindow.contentHeight,
          "the target frame derives its height from the window's own title bar height")

    MiniFloatingWindow.configure(window, on: screen)
    check(window.level == .floating && !window.hidesOnDeactivate,
          "Mini remains above other apps and does not hide on deactivation")
    check(window.collectionBehavior.contains(.canJoinAllSpaces) &&
              window.collectionBehavior.contains(.fullScreenAuxiliary) &&
              !window.collectionBehavior.contains(.moveToActiveSpace),
          "Mini joins every Space and can stay beside fullscreen apps without moving between Spaces")
    check(!window.isMovable && window.standardWindowButton(.zoomButton)?.isEnabled == false &&
              !window.styleMask.contains(.resizable),
          "Mini has a fixed bottom frame and no zoom-to-large-window action")
    check(MiniFloatingWindow.isDocked(window.frame, to: expected),
          "restored Mini window state is replaced by the full-width bottom frame")
    check(window.frame.width >= visible.width - 1 && window.frame.height == expected.height,
          "the docked window really is full-width after configure (frame \(window.frame))")

    // 幂等：已经贴好再配置一次不动窗口；半点以内的取整差不算「没贴好」，真正的移动才算。
    let docked = window.frame
    MiniFloatingWindow.configure(window, on: screen)
    check(window.frame == docked, "re-applying the configuration leaves a docked window untouched")
    check(MiniFloatingWindow.isDocked(docked.offsetBy(dx: 0.5, dy: -0.5), to: docked),
          "half-point rounding differences count as docked and do not trigger another setFrame")
    check(!MiniFloatingWindow.isDocked(docked.offsetBy(dx: 2, dy: 0), to: docked) &&
              !MiniFloatingWindow.isDocked(docked.insetBy(dx: 1, dy: 0), to: docked),
          "a real move or resize is not docked")
    window.close()

    // 回归（2026-11-29 真机诊断）：SwiftUI 的场景窗口是全尺寸内容视图，contentRect(forFrameRect:) 与
    // frame 同高——用它算标题栏高度得到 0，目标高度比系统要求的少一个标题栏，窗口在两个高度之间来回跳。
    let fullSize = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1512, height: 228),
                            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
    check(fullSize.frame.height - fullSize.contentRect(forFrameRect: fullSize.frame).height == 0,
          "precondition: a full-size-content window reports no title bar through contentRect(forFrameRect:)")
    MiniFloatingWindow.configure(fullSize, on: screen)
    check(fullSize.frame.height == expected.height,
          "a full-size-content (SwiftUI scene) window still docks at content height plus title bar (frame \(fullSize.frame))")
    check(MiniFloatingWindow.isDocked(fullSize.frame, to: expected),
          "the full-size-content window lands exactly on the docked frame")
    fullSize.close()
}

// MARK: - Mini 窗口挂载回调（切换到 Mini 的收尾以它为准）

@MainActor
private func miniWindowAttachHandoffTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let mini = makeOffscreenDriverStationWindow(identifier: NSUserInterfaceItemIdentifier("mini"))
    let main = makeOffscreenDriverStationWindow(identifier: NSUserInterfaceItemIdentifier("placeholder-main"))

    // 窗口流：mini 模式下收到挂载回调就完成切换；main 模式下只登记窗口、不动作。
    let flow = DriverStationWindowFlow()
    var effects: [DriverStationWindowFlow.Effect] = []
    flow.perform = { effects.append($0) }
    flow.noteMainWindowAttached(main)
    flow.noteMiniWindowAttached(mini)
    check(effects.isEmpty, "an attached mini window does nothing while in main mode")
    check(flow.attachedMainWindow === main && flow.attachedMiniWindow === mini,
          "the flow keeps the real scene windows registered at attach time")
    flow.send(.miniEntryTapped)
    flow.noteMiniWindowAttached(mini)
    check(effects == [.showMiniOnly, .showMiniOnly],
          "once the mini window is attached the switch completes and the main window retracts")
    flow.send(.miniWindowClosed)
    flow.noteMiniWindowAttached(mini)
    check(effects.count == 3 && effects.last == .showMainOnly,
          "a stale attach after returning to main does not re-apply the mini-only effect")
    main.close()
    mini.close()

    // WindowIdentity：挂上窗口 → 标识符写入、回调带上窗口、只回调一次；视图被挪到新窗口 → 再回调。
    let identifier = NSUserInterfaceItemIdentifier("MatchSticksDriverStaion.test.attach-window")
    var attachedWindows: [NSWindow] = []
    let identity = WindowIdentity(identifier: identifier, onAttach: { attachedWindows.append($0) })
    let first = makeOffscreenDriverStationWindow(identifier: NSUserInterfaceItemIdentifier("placeholder-a"))
    let hosting = NSHostingView(rootView: identity)
    first.contentView = hosting
    settleUI(0.15)
    check(first.identifier == identifier, "attaching WindowIdentity stamps its identifier onto the host window")
    check(attachedWindows.count == 1 && attachedWindows.first === first,
          "the attach callback fires exactly once and hands over the real window (fired \(attachedWindows.count))")
    let second = makeOffscreenDriverStationWindow(identifier: NSUserInterfaceItemIdentifier("placeholder-b"))
    second.contentView = hosting
    settleUI(0.15)
    check(second.identifier == identifier && attachedWindows.count == 2 && attachedWindows.last === second,
          "moving the view to a new window stamps the identifier and notifies again with the new window")
    first.close()
    second.close()
}

// MARK: - 标题栏右端的窗口操作区（真实 NSWindow）

@MainActor
private func windowChromeAccessoryTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let window = makeOffscreenDriverStationWindow(identifier: NSUserInterfaceItemIdentifier("MatchSticksDriverStaion.test.chrome-window"))
    window.setContentSize(NSSize(width: 600, height: 400))
    let probe = ChromeAccessoryView(rootView: Color.red.frame(width: 120, height: 24))
    window.contentView?.addSubview(probe)
    check(window.titlebarAccessoryViewControllers.count == 1,
          "mounting the probe adds exactly one title bar accessory")
    guard let accessory = window.titlebarAccessoryViewControllers.first else {
        window.close()
        return
    }
    check(accessory.layoutAttribute == .right, "the accessory is laid out at the right end of the title bar")
    window.layoutIfNeeded()
    settleUI(0.15)
    let frame = accessory.view.convert(accessory.view.bounds, to: nil)
    let windowWidth = window.frame.width
    check(abs(frame.maxX - windowWidth) <= 8,
          "the accessory hugs the window's right edge (maxX \(frame.maxX) of \(windowWidth))")
    check(frame.minY >= window.contentLayoutRect.maxY - 1,
          "the accessory sits inside the title bar strip (minY \(frame.minY), content top \(window.contentLayoutRect.maxY))")
    check(frame.height >= 20, "the accessory keeps its content height (\(frame.height))")
    check(frame.minX > windowWidth / 2, "the accessory lives in the right half of the window, clear of the sidebar divider")
    probe.removeFromSuperview()
    check(window.titlebarAccessoryViewControllers.isEmpty, "removing the probe removes the accessory")
    window.close()
}

@MainActor
private func settleUI(_ seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
}

// MARK: - 窗口切换决策（纯状态）

@MainActor
private func miniDriverStationWindowFlowTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // 决策表：入口点击 / 返回主窗 / Mini 被关闭 / 状态恢复误触发
    check(DriverStationWindowFlow.decide(.miniEntryTapped, mode: .main) == (.mini, .showMiniOnly),
          "tapping the mini entry switches to mini only")
    check(DriverStationWindowFlow.decide(.returnToMainTapped, mode: .mini) == (.main, .showMainOnly),
          "the restore control brings the main window back")
    check(DriverStationWindowFlow.decide(.miniWindowClosed, mode: .mini) == (.main, .showMainOnly),
          "closing the mini window always restores the main window (never a UI-less app)")
    check(DriverStationWindowFlow.decide(.miniWindowAppeared, mode: .main) == (.main, .showMainOnly),
          "a restoration-opened mini normalizes back to the main window")
    check(DriverStationWindowFlow.decide(.miniWindowAppeared, mode: .mini) == (.mini, .showMiniOnly),
          "mini appearing in mini mode completes the switch (main retracts only after mini is on screen)")
    // 幂等：重复/过时事件不重复执行窗口动作
    check(DriverStationWindowFlow.decide(.miniEntryTapped, mode: .mini) == (.mini, .none),
          "re-tapping the entry while already in mini does nothing")
    check(DriverStationWindowFlow.decide(.miniWindowClosed, mode: .main) == (.main, .none),
          "a stale close event while main is active does nothing")
    check(DriverStationWindowFlow.decide(.returnToMainTapped, mode: .main) == (.main, .none),
          "a stale restore event while main is active does nothing")

    // 可注入执行器：事件 → 恰好一次窗口效果，模式跟随决策
    let flow = DriverStationWindowFlow()
    var effects: [DriverStationWindowFlow.Effect] = []
    flow.perform = { effects.append($0) }
    check(flow.mode == .main, "fresh launch presents the main window")
    flow.send(.miniEntryTapped)
    check(flow.mode == .mini && effects == [.showMiniOnly], "entry tap opens mini and retracts main exactly once")
    flow.send(.miniEntryTapped)
    check(flow.mode == .mini && effects == [.showMiniOnly], "duplicate entry taps do not stack window actions")
    flow.send(.miniWindowClosed)
    check(flow.mode == .main && effects == [.showMiniOnly, .showMainOnly],
          "mini close restores the main window exactly once")
    flow.send(.miniWindowClosed)
    check(flow.mode == .main && effects == [.showMiniOnly, .showMainOnly],
          "duplicate close events do not stack window actions")

    check(DriverStationWindowFlow.decide(.permissionsRequested, mode: .mini) == (.main, .showMainOnly),
          "permission help restores the main window from Mini")
    check(DriverStationWindowFlow.decide(.permissionsRequested, mode: .main) == (.main, .none),
          "permission help does not duplicate window work in the main window")
    let permissionFlow = DriverStationWindowFlow()
    var permissionEffects: [DriverStationWindowFlow.Effect] = []
    permissionFlow.perform = { permissionEffects.append($0) }
    permissionFlow.send(.miniEntryTapped)
    permissionFlow.send(.permissionsRequested)
    permissionFlow.send(.permissionsRequested)
    check(permissionFlow.permissionsRequestPending && permissionEffects == [.showMiniOnly, .showMainOnly],
          "permission help leaves one pending navigation and one main-window effect")
    check(permissionFlow.consumePermissionsRequest(), "the main view consumes the pending permission navigation")
    check(!permissionFlow.permissionsRequestPending && !permissionFlow.consumePermissionsRequest(),
          "consumed permission navigation cannot select the page again")
}

// MARK: - 真实 NSWindow 应用层（隐藏主窗 / 恢复主窗 / 真实关闭事件联动）

@MainActor
private func miniDriverStationPresenterTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let previousActivationPolicy = NSApplication.shared.activationPolicy()
    NSApplication.shared.setActivationPolicy(.prohibited)
    defer { NSApplication.shared.setActivationPolicy(previousActivationPolicy) }

    // ===== A. 窗口重入安全（审查修复）：Mini 场景窗口不存在时绝不先隐藏主窗 =====
    // macOS 14+ 不保证已关闭的 SwiftUI 场景窗口残留在 NSApp.windows——本测试进程
    // 此刻没有任何 Mini 标识窗口，等价于「关闭后被系统回收」的再次进入。
    check(NSApp.windows.first { $0.identifier == DriverStationWindowPresenter.miniWindowIdentifier } == nil,
          "precondition: no stale mini window exists before the re-entry scenarios")
    let mainWindow = makeOffscreenDriverStationWindow(identifier: DriverStationWindowPresenter.mainWindowIdentifier)
    mainWindow.orderFront(nil)
    var fallbackOpens = 0
    DriverStationWindowPresenter.apply(.showMiniOnly, openMini: { fallbackOpens += 1 })
    check(fallbackOpens == 1,
          "re-entry with no mini window falls back to the real openWindow path")
    check(mainWindow.isVisible,
          "the fallback path never hides the main window first (no zero-visible-window state)")
    mainWindow.makeKeyAndOrderFront(nil)

    // ===== A2. 回归（2026-11-29 真机诊断）：SwiftUI 把 Mini 场景窗口的标识符写成场景 id "mini"，
    // 覆盖了我们写入的标识。按标识找 Mini 永远找不到 → 收起主窗的那一步永远不执行。
    // 现在 WindowIdentity 挂上窗口时把真实窗口登记进窗口流，收尾直接用窗口引用。
    do {
        var raceOpens = 0
        let raceFlow = DriverStationWindowFlow()
        raceFlow.noteMainWindowAttached(mainWindow)
        raceFlow.perform = { effect in
            DriverStationWindowPresenter.apply(effect, openMini: { raceOpens += 1 },
                                               knownMini: raceFlow.attachedMiniWindow,
                                               knownMain: raceFlow.attachedMainWindow)
        }
        raceFlow.send(.miniEntryTapped)
        check(raceOpens == 1 && mainWindow.isVisible,
              "entry with no registered mini window requests a rebuild and keeps main visible")
        let lateMini = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1280, height: 228),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: false)
        lateMini.isReleasedWhenClosed = false
        lateMini.identifier = NSUserInterfaceItemIdentifier("mini")   // SwiftUI 给场景窗口写的标识
        lateMini.makeKeyAndOrderFront(nil)   // 已上屏，但 WindowIdentity 还没挂上
        raceFlow.send(.miniWindowAppeared)
        check(mainWindow.isVisible && raceOpens == 2,
              "the onAppear handoff cannot find the mini window by our identifier (the reported bug: main stays on screen)")
        let identity = WindowIdentity(identifier: DriverStationWindowPresenter.miniWindowIdentifier,
                                      onAttach: { raceFlow.noteMiniWindowAttached($0) })
        lateMini.contentView = NSHostingView(rootView: identity)
        settleUI(0.15)
        check(raceFlow.attachedMiniWindow === lateMini,
              "WindowIdentity registers the real mini window as soon as it attaches")
        check(!mainWindow.isVisible && lateMini.isVisible,
              "the attach callback completes the switch: the main window retracts once the mini window is registered")
        // SwiftUI 之后再把标识改回场景 id（真机上就是如此）：已登记的窗口引用仍然有效，不会再请求重建。
        lateMini.identifier = NSUserInterfaceItemIdentifier("mini")
        raceFlow.send(.miniWindowAppeared)
        check(raceOpens == 2 && !mainWindow.isVisible && lateMini.isVisible,
              "a later handoff still uses the registered window even though SwiftUI re-stamped its identifier")
        raceFlow.perform = { _ in }
        lateMini.identifier = nil
        lateMini.close()
        mainWindow.makeKeyAndOrderFront(nil)
    }

    var miniWindow: NSWindow?
    check(mainWindow.isVisible, "offscreen fixture main window starts visible")

    let flow = DriverStationWindowFlow()
    var miniOpenCount = 0
    flow.perform = { effect in
        DriverStationWindowPresenter.apply(effect, openMini: {
            miniOpenCount += 1
            let window = makeOffscreenDriverStationWindow(identifier: DriverStationWindowPresenter.miniWindowIdentifier)
            window.makeKeyAndOrderFront(nil)
            miniWindow = window
        })
    }

    // ===== B. 全周期重入回归：入口 → Mini 上屏 → 真实 performClose → 再次入口 =====
    flow.send(.miniEntryTapped)
    check(miniOpenCount == 1, "showMiniOnly actually opens the mini window")
    check(miniWindow?.isVisible == true, "the fallback-created mini window is on screen")
    check(mainWindow.isVisible,
          "the fallback entry keeps the main window visible until mini is on screen (never zero windows)")
    flow.send(.miniWindowAppeared)
    check(!mainWindow.isVisible && miniWindow?.isVisible == true,
          "mini appearing completes the switch: main retracts, mini stays visible")

    // 恢复主窗：主窗回前台、Mini 收起
    flow.send(.returnToMainTapped)
    check(mainWindow.isVisible && miniWindow?.isVisible != true,
          "the restore control shows main and dismisses mini")

    // 回归（2026-11-29 真机）：主窗在收起期间被挪动（SwiftUI 重新显示场景窗口时会把它放回自己的
    // 默认位置），恢复后要回到收起前的位置，不能跳位。
    let frameBeforeHide = mainWindow.frame
    flow.send(.miniEntryTapped)
    check(!mainWindow.isVisible, "re-entry hides the main window again")
    mainWindow.setFrame(frameBeforeHide.offsetBy(dx: 55, dy: 0), display: false)
    flow.send(.returnToMainTapped)
    check(mainWindow.frame == frameBeforeHide,
          "the restored main window returns to where it was before hiding (frame \(mainWindow.frame))")
    settleUI(0.05)
    check(mainWindow.frame == frameBeforeHide, "the restored main window stays put on the next run-loop turn")

    // 直接走 presenter：恢复主窗对已隐藏主窗同样有效（仅 Mini 可见时点击恢复）
    mainWindow.orderOut(nil)
    DriverStationWindowPresenter.apply(.showMainOnly, openMini: {})
    check(mainWindow.isVisible, "showMainOnly un-hides an orderOut main window")

    // ===== C. 真实红绿灯关闭 → 再次入口（窗口重入核心回归）=====
    var closedCount = 0
    let closeFlow = DriverStationWindowFlow()
    closeFlow.perform = { effect in
        DriverStationWindowPresenter.apply(effect, openMini: {
            let window = miniWindow
                ?? makeOffscreenDriverStationWindow(identifier: DriverStationWindowPresenter.miniWindowIdentifier)
            window.makeKeyAndOrderFront(nil)
            miniWindow = window
        })
    }
    mainWindow.orderOut(nil)
    closeFlow.send(.miniEntryTapped)
    guard let miniForClose = miniWindow else {
        check(false, "close-path fixture mini window exists")
        mainWindow.close()
        return
    }
    miniForClose.makeKeyAndOrderFront(nil)
    let hosting = NSHostingView(rootView: MiniWindowCloseObserver {
        closeFlow.send(.miniWindowClosed)
        closedCount += 1
    })
    miniForClose.contentView = hosting
    let closeDeadline = Date().addingTimeInterval(0.2)
    while Date() < closeDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    miniForClose.performClose(nil)
    check(closedCount == 1, "closing the mini window via the red button fires the close observer exactly once")
    check(closeFlow.mode == .main, "the close event routes through the window flow")
    check(mainWindow.isVisible, "the real red-button close restores the hidden main window")

    // 再次入口：真实关闭过的 Mini 回到屏幕、主窗收起（macOS 不回收窗口的分支；
    // 「回收后再次进入」分支由开头 A 段在 NSApp.windows 真实无 Mini 时覆盖）
    closeFlow.send(.miniEntryTapped)
    check(miniForClose.isVisible && !mainWindow.isVisible,
          "re-entry after a real close shows a visible mini window and retracts main")
    miniForClose.performClose(nil)
    check(closedCount == 2, "a second real close fires the observer again")
    check(mainWindow.isVisible, "a second close still restores the main window (the cycle is stable)")

    mainWindow.close()
    miniWindow?.close()
}

@MainActor
private func makeOffscreenDriverStationWindow(identifier: NSUserInterfaceItemIdentifier) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: 320),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.identifier = identifier
    return window
}

// MARK: - 刷新反馈（真动作 + 旋转状态可结束 / 可再次触发）

@MainActor
private func miniDriverStationRefreshTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // 模型层：未连接 → 注入的刷新动作被真实调用；已连接 → 不打断链路、不假装刷新
    let refreshModel = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.refresh").defaults,
                               persistenceEnabled: false)
    var refreshCalls = 0
    refreshModel.robotConnectionRefresher = { refreshCalls += 1 }
    check(refreshModel.refreshRobotConnection(),
          "refresh while disconnected reports a real re-search was requested")
    check(refreshCalls == 1, "the injected robot re-search action runs exactly once per request")
    check(refreshModel.dsEvents.contains { $0.text.contains("重新搜索") },
          "requesting a re-search is logged where the operator can see it")
    refreshModel.commState = .connected(host: "127.0.0.1")
    check(!refreshModel.refreshRobotConnection(),
          "refresh while connected does not claim a re-search")
    check(refreshCalls == 1,
          "refresh while connected does not touch the live control link")
    check(refreshModel.dsEvents.contains { $0.text.contains("已连接") },
          "refresh while connected explains itself in the log")

    // 未注入（生产路径）：调用真实 DSClient.refreshConnection（未 start → 无副作用，不崩溃）
    let productionModel = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.refresh2").defaults,
                                  persistenceEnabled: false)
    check(productionModel.refreshRobotConnection(),
          "the production refresh path stays callable without a started control loop")

    // 反馈流：注入时钟；点击 → 动作 + 旋转开始；超时或通信变化 → 结束；可再次触发
    var now = Date(timeIntervalSinceReferenceDate: 0)
    var actions = 0
    let refresh = RobotRefreshFlow(clock: { now }, action: { actions += 1; return true })
    check(!refresh.isRefreshing, "idle refresh feedback does not spin")
    refresh.request()
    check(actions == 1 && refresh.isRefreshing, "clicking refresh performs the action and starts the spin")
    now += 0.1
    refresh.settle()
    check(refresh.isRefreshing, "the spin keeps going while the re-search is in flight")
    now += RobotRefreshFlow.maxSpinInterval
    refresh.settle()
    check(!refresh.isRefreshing, "the spin ends after the bounded in-flight window")

    refresh.request()
    check(actions == 2 && refresh.isRefreshing && refresh.generation == 2,
          "a second click triggers the action again with a fresh spin generation")
    now += 0.1
    refresh.noteCommStateChange()
    check(!refresh.isRefreshing, "a robot communication change ends the spin early")

    // 动作拒绝（已连接）：不转、不计数——视觉反馈不允许脱离真实动作
    let refused = RobotRefreshFlow(clock: { now }, action: { actions += 1; return false })
    refused.request()
    check(!refused.isRefreshing, "a refused re-search never starts a fake spin")
    refused.request()
    check(actions == 4, "each click still reaches the action so the model can explain refusals")
    check(!refused.isRefreshing, "repeated refused clicks never spin")
}

extension String {
    /// 从 `from`（不含）到 `to`（不含）截取；任一标记缺失返回空串（守卫测试可分辨）。
    func slice(from start: String, to end: String) -> Substring {
        guard let startRange = range(of: start) else { return Substring() }
        guard let endRange = range(of: end, range: startRange.upperBound..<endIndex) else { return Substring() }
        return self[startRange.upperBound..<endRange.lowerBound]
    }
}
