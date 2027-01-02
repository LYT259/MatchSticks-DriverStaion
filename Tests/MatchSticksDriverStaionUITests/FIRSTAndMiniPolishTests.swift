import AppKit
import SwiftUI
import DSCore

// MARK: - Issue #707：FIRST Driver Station 与 Mini 界面缺陷修复与回归守卫
//
// 覆盖全部 7 项修复：
// 1. FIRSTDSEnableGateNotice 在 secondaryPanel 中对齐 x: 0、动态高度且「权限与帮助」按钮不溢出右栏；
// 2. FIRSTDSPresentation 与 FIRSTDSMainPage 在断联时优先判定 !connected，绝不残留 "Browned Out"；
// 3. MiniEStopControl 锁存禁用态对比度 ≥ 4.5:1（不再整块 opacity 0.4 洗白），MiniRefreshButton 禁用态清晰压暗，
//    MiniEnableGateNotice 仅在全局停机门为当前阻断原因时展示「权限与帮助」；
// 4. FIRSTDSSettingsPage 打开即带出 model.teamNumber、动态显示 model.practiceSeasonYear、启用真实滚动条、
//    Shortcuts/About 弹窗提供 Close 关闭按钮；
// 5. FIRSTDSGamepadPage 轴标签不截断且 6 行（含 R Trigger）完整落入 145pt 卡片；
//    FIRSTDSAlertsTable 取消 190pt 硬编码宽、列宽不截断 Active/Medium、顶部为 32×32 Pop-out 浮层留白；
//    FIRSTDSMainPage 的 "No FMS" 不溢出 statusColumn、连接态电压 12.34V 不截断、图表右轴标签避开主刻度线；
// 6. Roboto / Roboto Mono 通过 PostScript 命名实例加载，避免 macOS 26 字重告警并还原真实字重；
// 7. aiControlLocked 在 MiniNIClassicView / FIRSTDSMainPage / FIRSTDSSettingsPage / FIRSTDSGamepadPage 全面禁用对齐，
//    且清理 MiniNIClassicView 中 macOS 26 已废弃的 Text + Text 拼接。

private struct PolishTestCLIFS: AICLIFileSystem {
    func available(_ executable: URL) -> Bool { false }
    func occupied(_ url: URL) -> Bool { false }
    func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool { false }
}

private func srgbLuminance(r: Double, g: Double, b: Double) -> Double {
    func linear(_ c: Double) -> Double {
        c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
}

private func wcagContrast(fg: (Double, Double, Double), bg: (Double, Double, Double)) -> Double {
    let l1 = srgbLuminance(r: fg.0, g: fg.1, b: fg.2)
    let l2 = srgbLuminance(r: bg.0, g: bg.1, b: bg.2)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
}

private func resolveSRGB(_ color: Color, appearance name: NSAppearance.Name) -> (Double, Double, Double, Double) {
    let appearance = NSAppearance(named: name)
    var resolved = NSColor.black
    appearance?.performAsCurrentDrawingAppearance {
        resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.black
    }
    return (Double(resolved.redComponent), Double(resolved.greenComponent),
            Double(resolved.blueComponent), Double(resolved.alphaComponent))
}

private func composite(over bg: (Double, Double, Double),
                       fg: (Double, Double, Double),
                       alpha: Double) -> (Double, Double, Double) {
    (fg.0 * alpha + bg.0 * (1 - alpha),
     fg.1 * alpha + bg.1 * (1 - alpha),
     fg.2 * alpha + bg.2 * (1 - alpha))
}

@MainActor
private func axAttr(_ element: AnyObject, _ getter: String) -> Any? {
    let selector = NSSelectorFromString(getter)
    guard element.responds(to: selector) else { return nil }
    return element.perform(selector)?.takeUnretainedValue()
}

@MainActor
private func axRect(_ element: AnyObject) -> CGRect {
    let selector = NSSelectorFromString("accessibilityFrame")
    guard element.responds(to: selector) else { return .zero }
    typealias FrameIMP = @convention(c) (AnyObject, Selector) -> CGRect
    return unsafeBitCast(element.method(for: selector), to: FrameIMP.self)(element, selector)
}

@MainActor
private func axEnabled(_ element: AnyObject) -> Bool? {
    let selector = NSSelectorFromString("isAccessibilityEnabled")
    guard element.responds(to: selector) else { return nil }
    typealias BoolIMP = @convention(c) (AnyObject, Selector) -> Bool
    return unsafeBitCast(element.method(for: selector), to: BoolIMP.self)(element, selector)
}

@MainActor
private func axNodes(in root: AnyObject, where predicate: (AnyObject) -> Bool) -> [AnyObject] {
    var result: [AnyObject] = []
    func visit(_ object: Any, depth: Int) {
        guard depth < 60 else { return }
        let element = object as AnyObject
        if predicate(element) { result.append(element) }
        for child in axAttr(element, "accessibilityChildren") as? [Any] ?? [] {
            visit(child, depth: depth + 1)
        }
    }
    visit(root, depth: 0)
    return result
}

@MainActor
private func axStrings(of element: AnyObject) -> String {
    let label = axAttr(element, "accessibilityLabel") as? String ?? ""
    let title = axAttr(element, "accessibilityTitle") as? String ?? ""
    let value = axAttr(element, "accessibilityValue") as? String ?? ""
    return [label, title, value].filter { !$0.isEmpty }.joined(separator: " | ")
}

@MainActor
private func makePolishModel(
    suiteSuffix: String,
    stopGateEnabled: Bool = true
) -> DSModel {
    let settings = TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.polish.\(suiteSuffix)")
    let model = DSModel(settingsDefaults: settings.defaults, persistenceEnabled: false,
                        globalStopTap: TestStopTap(enabled: stopGateEnabled))
    model.enableDisableSoundsEnabled = false
    model.soundsEnabled = false
    model.dslogEnabled = false
    model.practiceCountdownSpeech = CountdownSpeechSpy()
    model.practiceAudio.playHandler = { _ in }
    model.practiceAudio.finishHandler = {}
    model.estopSoundPlayer = {}
    model.hidPoller = { [] }
    return model
}

@MainActor
private func makePolishAILockedModel(dir: URL) -> (model: DSModel, ipc: AIIPCClient?, pendingDone: DispatchSemaphore) {
    let socket = AILocalEndpoint(address: dir.appendingPathComponent("ai.sock").path)
    let token = dir.appendingPathComponent("ai.token").path
    let cli = AICLIPath(
        home: dir,
        executable: dir.appendingPathComponent("MatchSticksDriverStaionCLI"),
        searchPath: "",
        fileSystem: PolishTestCLIFS()
    )
    let config = AIDesktopConfiguration(
        endpoint: socket,
        tokenFile: token,
        auditDirectory: dir,
        ntPort: 5810,
        clock: AISystemMonotonicClock(),
        cli: cli
    )
    let settings = TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.polish.ailock")
    let model = DSModel(settingsDefaults: settings.defaults, persistenceEnabled: false,
                        globalStopTap: TestStopTap(), aiConfiguration: config)
    model.enableDisableSoundsEnabled = false
    model.soundsEnabled = false
    model.dslogEnabled = false
    model.practiceCountdownSpeech = CountdownSpeechSpy()
    model.practiceAudio.playHandler = { _ in }
    model.practiceAudio.finishHandler = {}
    model.estopSoundPlayer = {}
    model.hidPoller = { [] }
    model.aiLifecycleMonitorOverrideForTest = true
    model.manualIP = "127.0.0.1"
    model.commState = .connected(host: "127.0.0.1")
    model.robotTrace.hasRobotCode = true
    model.beatHeartbeatForAITest()
    model.pollAndPublishSnapshot()

    let pendingDone = DispatchSemaphore(value: 0)
    var policy = AIPolicy.preset(.simOnly)
    policy.guardrails.requirePerEnableApproval = true
    guard model.applyAIPolicy(policy), model.startAIListening() else {
        pendingDone.signal()
        return (model, nil, pendingDone)
    }
    var ipcOptions = AIIPCClient.Options()
    ipcOptions.tokenFilePath = token
    let ipc = AIIPCClient(endpoint: socket, options: ipcOptions)
    DispatchQueue.global().async {
        defer { pendingDone.signal() }
        do {
            try ipc.connect()
            _ = try? ipc.call("enable", params: ["duration": 3])
        } catch {}
    }
    let deadline = Date().addingTimeInterval(3.0)
    while Date() < deadline {
        model.beatHeartbeatForAITest()
        model.pollAndPublishSnapshot()
        model.refreshAIState()
        if model.aiControlLocked { break }
        RunLoop.main.run(until: Date().addingTimeInterval(0.015))
    }
    model.refreshAIState()
    return (model, ipc, pendingDone)
}

@MainActor
func firstAndMiniPolishTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // ===== 1. [P1] FIRSTDSEnableGateNotice：x: 0 对齐、动态高度、权限按钮不溢出右栏 =====
    do {
        let model = makePolishModel(suiteSuffix: "gate-notice", stopGateEnabled: false)
        model.teamNumber = 1234
        model.commState = .connected(host: "10.12.34.2")
        model.robotTrace.hasRobotCode = true
        model.batteryVolts = 12.34
        let flow = DriverStationWindowFlow()
        let stage = RenderStage(FIRSTDriverStationView(model: model, flow: flow, refresh: RobotRefreshFlow()),
                                width: 1280, height: 200)
        defer { stage.close() }
        guard let bmp = stage.capture() else {
            check(false, "#707 FIRST gate notice renders offscreen")
            return
        }
        dumpReplicaBitmap(bmp, name: "after-first-ds-gate-notice-main-1280x200@2x")
        let pixels = PixelPage(bitmap: bmp)
        // 右面板内容区起点 x = 845, y = 5；提示条必须从 x = 845 起步，不再右移 45pt 到 890。
        check(pixels.near(852, 12, 0x464646),
              "#707 FIRSTDSEnableGateNotice starts at secondaryPanel leading edge (x=0, content x=845) instead of shifting +45pt")
        // 右图标栏 x = 1240...1280 保持原窗口底色，不被提示条或权限按钮压盖。
        check(pixels.near(1248, 12, 0x181818),
              "#707 FIRSTDSEnableGateNotice never overhangs into the right icon rail")

        let permButtons = axNodes(in: stage.hosting) {
            (axAttr($0, "accessibilityLabel") as? String == tr("权限与帮助")
                || axAttr($0, "accessibilityTitle") as? String == tr("权限与帮助"))
                && $0.responds(to: NSSelectorFromString("accessibilityPerformPress"))
        }
        check(permButtons.count == 1, "#707 FIRSTDSEnableGateNotice exposes one pressable Permissions & Help button")
        if let btn = permButtons.first {
            let rect = axRect(btn)
            check(rect.minX >= 845 && rect.maxX <= 1236,
                  "#707 Permissions & Help button stays strictly inside secondaryPanel (\(rect.minX)...\(rect.maxX) <= 1236)")
            // 按钮所在中心点点击应能触发权限导航。
            let topLeftY = CGFloat(stage.height) - rect.midY
            stage.click(x: rect.midX, y: topLeftY)
            check(flow.permissionsRequestPending,
                  "#707 clicking FIRSTDSEnableGateNotice Permissions & Help routes to permissions")
        }

        // 急停锁存时，即使全局停机门也未就绪，不应在急停文案旁展示误导性的「权限与帮助」按钮。
        model.triggerEstop()
        check(!FIRSTDSEnableGateNotice.showsPermissionsAction(for: model),
              "#707 FIRSTDSEnableGateNotice hides Permissions & Help when E-Stop is the active explanation")
        model.resetEstop()
        // 切到 Settings 页（左栏显示已初始化的 Team Number 1234，右栏同时展示 x: 0 动态高度的 EnableGateNotice）
        stage.click(x: 20, y: 125)
        if let combined = stage.capture() {
            dumpReplicaBitmap(combined, name: "after-first-ds-settings-gate-notice-1280x200@2x")
        }
    }

    // ===== 2. [P1] 离线状态优先级：!connected 必须排在 brownout 之前 =====
    do {
        let offlineNoRadio = FIRSTDSReadout.condition(
            estop: false, remoteEstop: false, watchdogHealthy: true, brownout: true,
            connected: false, radioReachable: false, hasCode: true, codeStarting: false,
            enabled: false, robotEnabled: false, mode: .teleoperated
        )
        let offlineNoRobot = FIRSTDSReadout.condition(
            estop: false, remoteEstop: false, watchdogHealthy: true, brownout: true,
            connected: false, radioReachable: true, hasCode: true, codeStarting: false,
            enabled: false, robotEnabled: false, mode: .teleoperated
        )
        let onlineBrownout = FIRSTDSReadout.condition(
            estop: false, remoteEstop: false, watchdogHealthy: true, brownout: true,
            connected: true, radioReachable: true, hasCode: false, codeStarting: false,
            enabled: false, robotEnabled: false, mode: .teleoperated
        )
        check(offlineNoRadio == .noRadio, "#707 offline with stale brownout reports No Radio, never Browned Out")
        check(offlineNoRobot == .noRobot, "#707 offline with reachable radio and stale brownout reports No Robot, never Browned Out")
        check(onlineBrownout == .brownedOut, "#707 connected brownout still reports Browned Out ahead of No Robot Code")

        let model = makePolishModel(suiteSuffix: "offline-brownout")
        model.robotStatus.brownout = true
        model.commState = .idle
        let stage = RenderStage(FIRSTDSMainPage(model: model), width: 400, height: 200)
        defer { stage.close() }
        let offlineTexts = axNodes(in: stage.hosting) { _ in true }.map(axStrings).joined(separator: "\n")
        check(offlineTexts.contains("No Radio") && !offlineTexts.contains("Browned Out"),
              "#707 FIRSTDSMainPage renders No Radio instead of stale Browned Out while disconnected")
        model.commState = .connected(host: "10.12.34.2")
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        stage.hosting.layoutSubtreeIfNeeded()
        let onlineTexts = axNodes(in: stage.hosting) { _ in true }.map(axStrings).joined(separator: "\n")
        check(onlineTexts.contains("Browned Out"),
              "#707 FIRSTDSMainPage renders Browned Out when connected and brownout is live")
    }

    // ===== 3. [P1] Mini 急停锁存禁用态对比度 ≥ 4.5:1、MiniRefreshButton 禁用态压暗、MiniEnableGateNotice =====
    do {
        let lightSurfaces: [(Double, Double, Double)] = [
            (244.0 / 255.0, 244.0 / 255.0, 246.0 / 255.0),
            (232.0 / 255.0, 232.0 / 255.0, 236.0 / 255.0),
        ]
        let darkSurfaces: [(Double, Double, Double)] = [
            (25.0 / 255.0, 25.0 / 255.0, 27.0 / 255.0),
            (50.0 / 255.0, 50.0 / 255.0, 55.0 / 255.0),
        ]
        let contrastCases: [(String, NSAppearance.Name, [(Double, Double, Double)])] = [
            ("light", .aqua, lightSurfaces),
            ("dark", .darkAqua, darkSurfaces),
        ]
        for (modeName, appearance, surfaces) in contrastCases {
            let danger = resolveSRGB(DSTheme.danger, appearance: appearance)
            let fg = resolveSRGB(MiniEStopControl.latchedForeground, appearance: appearance)
            for surface in surfaces {
                let bg = composite(over: surface, fg: (danger.0, danger.1, danger.2),
                                   alpha: MiniEStopControl.latchedFillOpacity)
                let ratio = wcagContrast(fg: (fg.0, fg.1, fg.2), bg: bg)
                check(ratio >= 4.5,
                      "#707 MiniEStopControl latched contrast in \(modeName) mode meets WCAG AA ≥ 4.5:1 (got \(String(format: "%.2f", ratio)):1)")
            }
        }

        // 渲染浅色 / 深色下的锁存态 MiniChromeControls，验证视觉呈现与刷新按钮禁用态压暗。
        let model = makePolishModel(suiteSuffix: "mini-contrast")
        model.commState = .idle
        let enabledRefresh = renderOffscreenBitmap(
            MiniRefreshButton(model: model).frame(width: 28, height: 28),
            width: 28, height: 28, scale: 2, appearance: .darkAqua
        ).bitmap
        model.commState = .connected(host: "10.12.34.2")
        let disabledRefresh = renderOffscreenBitmap(
            MiniRefreshButton(model: model).frame(width: 28, height: 28),
            width: 28, height: 28, scale: 2, appearance: .darkAqua
        ).bitmap
        if let onBmp = enabledRefresh, let offBmp = disabledRefresh {
            let onAlpha = PixelPage(bitmap: onBmp).alpha(x: 6, y: 6) ?? 0
            let offAlpha = PixelPage(bitmap: offBmp).alpha(x: 6, y: 6) ?? 1
            check(onAlpha > 0.95 && offAlpha < 0.75,
                  "#707 MiniRefreshButton visually dims when disabled (alpha \(onAlpha) -> \(offAlpha))")
        } else {
            check(false, "#707 MiniRefreshButton renders enabled and disabled bitmaps")
        }

        model.triggerEstop()
        var chromeShots: [NSBitmapImageRep] = []
        for (tag, scheme, appearance) in [
            ("dark", ColorScheme.dark, NSAppearance.Name.darkAqua),
            ("light", ColorScheme.light, NSAppearance.Name.aqua),
        ] {
            let chrome = HStack(spacing: 8) {
                MiniChromeControls(model: model, windowFlow: DriverStationWindowFlow())
            }
            .padding(10)
            .background(DSTheme.canvas)
            .environment(\.colorScheme, scheme)
            if let shot = renderOffscreenBitmap(chrome, width: 640, height: 48, scale: 2, appearance: appearance).bitmap {
                dumpReplicaBitmap(shot, name: "after-mini-estop-latched-\(tag)@2x")
                chromeShots.append(shot)
                let px = PixelPage(bitmap: shot)
                // 确认锁存态急停按钮中同时存在清晰的「急停」文字/图标前景像素（不再因 .plain 禁用态被二次洗白）
                let expectedHex: UInt32 = tag == "dark" ? 0xFFA39E : 0x9E1C16
                check(px.hasColor(expectedHex, in: CGRect(x: 24, y: 12, width: 68, height: 24), tolerance: 0.10),
                      "#707 MiniEStopControl latched \(tag) renders crisp high-contrast foreground without opacity washout")
            }
        }
        if chromeShots.count == 2,
           let combined = NSBitmapImageRep(
               bitmapDataPlanes: nil, pixelsWide: 1280, pixelsHigh: 192,
               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
           ),
           let ctx = NSGraphicsContext(bitmapImageRep: combined) {
            combined.size = NSSize(width: 640, height: 96)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.scaleBy(x: 2, y: 2)
            // AppKit 位图上下文原点在左下角：dark 放上半（y=48）、light 放下半（y=0）
            chromeShots[0].draw(in: NSRect(x: 0, y: 48, width: 640, height: 48))
            chromeShots[1].draw(in: NSRect(x: 0, y: 0, width: 640, height: 48))
            NSGraphicsContext.restoreGraphicsState()
            dumpReplicaBitmap(combined, name: "after-mini-estop-latched-dual@2x")
        }

        // MiniEnableGateNotice 权限按钮仅在全局停机门为当前阻断原因时显示。
        let gateModel = makePolishModel(suiteSuffix: "mini-gate-cta", stopGateEnabled: false)
        gateModel.commState = .idle
        check(!MiniEnableGateNotice.showsPermissionsAction(for: gateModel),
              "#707 MiniEnableGateNotice hides Permissions & Help next to offline explanation")
        gateModel.commState = .connected(host: "10.12.34.2")
        check(MiniEnableGateNotice.showsPermissionsAction(for: gateModel),
              "#707 MiniEnableGateNotice shows Permissions & Help when global stop gate is the active blocker")
        gateModel.triggerEstop()
        check(!MiniEnableGateNotice.showsPermissionsAction(for: gateModel),
              "#707 MiniEnableGateNotice hides Permissions & Help next to E-Stop explanation")
        gateModel.resetEstop()
    }

    // ===== 4. [P2] FIRSTDSSettingsPage：teamText 初始化、动态赛季年份、Close 按钮、真实滚动条 =====
    do {
        check(FIRSTDSSettingsPage.formattedTeamNumber(1234) == "1234"
                  && FIRSTDSSettingsPage.formattedTeamNumber(0) == "",
              "#707 FIRSTDSSettingsPage formats positive team numbers and keeps 0 blank")

        let model = makePolishModel(suiteSuffix: "settings")
        model.teamNumber = 1234
        model.practiceSeasonYear = 2025
        let stage = RenderStage(FIRSTDriverStationView(model: model, flow: DriverStationWindowFlow(), refresh: RobotRefreshFlow()),
                                width: 1280, height: 200)
        defer { stage.close() }
        // 点击左栏第 3 格（Settings）
        stage.click(x: 20, y: 125)
        guard let bmp = stage.capture() else {
            check(false, "#707 FIRST DS Settings page renders offscreen")
            return
        }
        dumpReplicaBitmap(bmp, name: "after-first-ds-settings-1280x200@2x")
        let pixels = PixelPage(bitmap: bmp)
        // Team Number 输入框位于内容坐标 x=50...165, y=27...59，里面必须有白色数字像素（不再空白）。
        check(pixels.hasColor(0xFFFFFF, in: CGRect(x: 56, y: 32, width: 70, height: 22)),
              "#707 FIRST DS Settings Team Number input renders model.teamNumber instead of opening blank")
        // 在 AX 树里确认 teamText 与动态赛季年份 2025（而非硬编码 2026）。
        let allAX = axNodes(in: stage.hosting) { _ in true }.map(axStrings)
        check(allAX.contains { $0.contains("Team Number") && $0.contains("1234") },
              "#707 FIRST DS Settings Team Number AX field carries 1234 on first open")
        check(allAX.contains { $0.contains("Dashboard (Year: 2025)") }
                  && !allAX.contains { $0.contains("Dashboard (Year: 2026)") },
              "#707 FIRST DS Settings Dashboard year binds dynamically to model.practiceSeasonYear")

        // Shortcuts 与 About 弹窗各自渲染并带可按的 Close 按钮。
        let shortcutsStage = RenderStage(FIRSTDSShortcutsSheet(), width: 480, height: 340)
        defer { shortcutsStage.close() }
        let shortcutsClose = axNodes(in: shortcutsStage.hosting) {
            (axAttr($0, "accessibilityTitle") as? String == "Close"
                || axAttr($0, "accessibilityLabel") as? String == "Close")
                && $0.responds(to: NSSelectorFromString("accessibilityPerformPress"))
        }
        check(!shortcutsClose.isEmpty, "#707 FIRSTDSShortcutsSheet exposes a pressable Close button")

        let aboutStage = RenderStage(FIRSTDSAboutSheet(), width: 360, height: 160)
        defer { aboutStage.close() }
        let aboutClose = axNodes(in: aboutStage.hosting) {
            (axAttr($0, "accessibilityTitle") as? String == "Close"
                || axAttr($0, "accessibilityLabel") as? String == "Close")
                && $0.responds(to: NSSelectorFromString("accessibilityPerformPress"))
        }
        check(!aboutClose.isEmpty, "#707 FIRSTDSAboutSheet exposes a pressable Close button")
    }

    // ===== 5. [P2] FIRST DS 几何：Gamepads 6 轴不裁切、Alerts 全宽与防遮挡、Main 列宽与图表右轴 =====
    do {
        // 5a) Gamepads：6 个轴标签清晰不重名，全部 6 行落入 145pt 卡片内。
        let samplePad = HIDDeviceSnapshot(
            uniqueID: "polish-pad", name: "DualSense Edge Wireless Controller",
            vendorID: 0x054C, productID: 0x0DF2,
            axes: [0.25, -0.5, 0.4, -0.3, 0.65, 0.85],
            axisUsages: [0x30, 0x31, 0x32, 0x35, 0x33, 0x34],
            buttons: 0b1011, buttonCount: 16, povs: [9000], isXbox: false, mode: .directInput,
            polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false)
        )
        let padSlot = JoystickSlot(index: 0, device: samplePad)
        let padSkin = GamepadProfile.detect(vendorID: samplePad.vendorID, productID: samplePad.productID, name: samplePad.name)
        let padState = GamepadLayout.layout(for: padSkin, mode: .directInput).state(for: GamepadSample(slot: padSlot))
        let rows = FIRSTDSGamepadPage.axisRows(padState)
        check(rows.map(\.name) == ["L Stick X", "L Stick Y", "R Stick X", "R Stick Y", "L Trigger", "R Trigger"],
              "#707 FIRSTDSGamepadPage uses crisp distinct axis labels for all 6 axes")
        let totalAxisHeight = CGFloat(rows.count) * FIRSTDSGamepadPage.axisRowHeight
            + CGFloat(rows.count - 1) * FIRSTDSGamepadPage.axisRowSpacing
        // 卡片 145pt - 上下 padding 12pt - 分段栏 20pt - 间距 5pt = 108pt
        check(totalAxisHeight <= 108,
              "#707 FIRSTDSGamepadPage 6 axis rows (\(totalAxisHeight)pt) fit inside 108pt inner height without bottom clipping")

        let model = makePolishModel(suiteSuffix: "geometry")
        model.teamNumber = 1234
        model.commState = .connected(host: "10.12.34.2")
        model.robotTrace.hasRobotCode = true
        model.batteryVolts = 12.34
        model.batteryHistory = [12.1, 12.25, 12.34, 12.30, 12.34]
        model.lossHistory = [LossPoint(t: Date(timeIntervalSinceNow: -2), loss: 0),
                             LossPoint(t: Date(), loss: 4)]
        model.macCPUHistory = [MacCPUHistorySample(timestamp: Date(timeIntervalSinceNow: -2), systemPercent: 18, loads: []),
                               MacCPUHistorySample(timestamp: Date(), systemPercent: 32, loads: [])]
        model.joystickSlots = [padSlot]

        var highAlert = NICodec.ErrorMessage()
        highAlert.flags = 0x01
        highAlert.details = "Drive motor overcurrent warning on bus 0"
        var medAlert = NICodec.ErrorMessage()
        medAlert.flags = 0x00
        medAlert.details = "Gyro calibration taking longer than expected"
        model.errorMessages = [highAlert, medAlert]

        let stage = RenderStage(FIRSTDriverStationView(model: model, flow: DriverStationWindowFlow(), refresh: RobotRefreshFlow()),
                                width: 1280, height: 200)
        defer { stage.close() }
        // 5c) Main + Chart（连接态 12.34V）
        guard let mainBmp = stage.capture() else {
            check(false, "#707 FIRST DS connected Main renders offscreen")
            return
        }
        dumpReplicaBitmap(mainBmp, name: "after-first-ds-main-connected-1280x200@2x")
        let mainPx = PixelPage(bitmap: mainBmp)
        // "No FMS" 不溢出 53pt statusColumn（右缘 x=493，494…497 为卡片间深灰背景 0x181818）
        check(!mainPx.hasColor(0xFFFFFF, in: CGRect(x: 493.5, y: 12, width: 3.5, height: 18)),
              "#707 FIRSTDSMainPage 'No FMS' stays inside 53pt statusColumn without right-edge overflow")
        // 连接态电压 " 12.34V" 在 batteryCard（x=498...667）内完整显示且不溢出右缘
        check(mainPx.hasColor(0xFFFFFF, in: CGRect(x: 611, y: 16, width: 52, height: 18))
                  && !mainPx.hasColor(0xFFFFFF, in: CGRect(x: 667.5, y: 12, width: 3, height: 20)),
              "#707 FIRSTDSMainPage connected voltage 12.34V renders cleanly inside batteryCard")
        // 图表右 Y 轴刻度线伸到 plot.maxX + 9 = (845 + 51 + 288) + 9 = 1193；标签改到 plot.maxX + 12 = 1196，
        // 中间 1194.5 处应是干净的卡片底色 0x2B2B2B，无标签重叠。
        check(mainPx.near(1194.5, 26, 0x2B2B2B) && mainPx.near(1194.5, 100, 0x2B2B2B),
              "#707 FIRSTDSChart right Y-axis labels sit clear of major ticks (plot.maxX + 12)")

        // 5a) 切到 Gamepads 页并截图，确认第 6 行（R Trigger）的绿色进度条在 145pt 卡片底部以内可见。
        stage.click(x: 20, y: 75)
        guard let padBmp = stage.capture() else {
            check(false, "#707 FIRST DS Gamepads page renders offscreen")
            return
        }
        dumpReplicaBitmap(padBmp, name: "after-first-ds-gamepads-dark")
        let padPx = PixelPage(bitmap: padBmp)
        // 第 6 行（index 5）中心约在 y = 50 + 6 + 20 + 5 + 5*(15+3) + 7.5 = 178.5（< 卡片底边 195）
        check(padPx.hasPixel(in: CGRect(x: 256, y: 173, width: 120, height: 12)) {
            $0.1 > 0.4 && $0.1 > $0.0 + 0.1 && $0.1 > $0.2 + 0.1
        }, "#707 FIRSTDSGamepadPage 6th axis (R Trigger) renders fully inside the 145pt card without bottom clipping")

        // 5b) 切到 Display and Alerts 页并截图，检查宽屏扩展与表头不被 32×32 Pop-out 遮挡。
        stage.click(x: 1260, y: 125)
        guard let alertsBmp = stage.capture() else {
            check(false, "#707 FIRST DS Display and Alerts page renders offscreen")
            return
        }
        dumpReplicaBitmap(alertsBmp, name: "after-first-ds-display-alerts-1280x200@2x")
        check(FIRSTDSAlertsTable.topOverlayClearance >= 40
                  && FIRSTDSAlertsTable.activeWidth >= 42
                  && FIRSTDSAlertsTable.levelWidth >= 44,
              "#707 FIRSTDSAlertsTable reserves pop-out clearance and non-truncating Active/Level widths")
        // 在宽容器（420pt）中直接渲染 FIRSTDSAlertsTable，确认取消 190pt 硬编码宽、文字能铺展到 260pt 以后。
        if let wideAlerts = renderOffscreenBitmap(
            FIRSTDSCard { FIRSTDSAlertsTable(model: model, title: "Alerts") }
                .frame(width: 420, height: 190)
                .environment(\.colorScheme, .dark),
            width: 420, height: 190, scale: 2, appearance: .darkAqua
        ).bitmap {
            let widePx = PixelPage(bitmap: wideAlerts)
            check(widePx.hasColor(0xFFFFFF, in: CGRect(x: 240, y: 60, width: 160, height: 42)),
                  "#707 FIRSTDSAlertsTable expands past 190pt in wide containers instead of clipping at 190pt")
        } else {
            check(false, "#707 wide FIRSTDSAlertsTable renders offscreen")
        }
    }

    // ===== 6. [P2] 非可变 Roboto 字重映射 + 清理 MiniNIClassicView 废弃 Text + Text =====
    do {
        AppFonts.registerBundled()
        let robotoCases: [(Font.Weight, String)] = [
            (.regular, "Roboto-Regular"),
            (.medium, "Roboto-Medium"),
            (.semibold, "Roboto-Bold"),
            (.bold, "Roboto-Bold"),
        ]
        for (weight, expected) in robotoCases {
            let actual = AppFonts.robotoPostScriptName(for: weight)
            check(actual == expected && AppFonts.isAvailable(postScriptName: actual),
                  "#707 AppFonts maps Roboto \(weight) -> \(expected) and resolves NSFont")
        }
        let monoCases: [(Font.Weight, String)] = [
            (.regular, "RobotoMono-Regular"),
            (.medium, "RobotoMono-Medium"),
            (.semibold, "RobotoMono-SemiBold"),
            (.bold, "RobotoMono-Bold"),
        ]
        for (weight, expected) in monoCases {
            let actual = AppFonts.robotoMonoPostScriptName(for: weight)
            check(actual == expected && AppFonts.isAvailable(postScriptName: actual),
                  "#707 AppFonts maps Roboto Mono \(weight) -> \(expected) and resolves NSFont")
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func readSource(_ relative: String) -> String {
            (try? String(contentsOf: repoRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
        }
        let skinSrc = readSource("Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSSkin.swift")
        let niSrc = readSource("Sources/MatchSticksDriverStaion/Views/MiniNIClassicView.swift")
        let settingsSrc = readSource("Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSSettingsPage.swift")
        check(!skinSrc.contains(".custom(\"Roboto\""), "#707 FIRSTDSSkin no longer calls .custom(\"Roboto\", ...).weight(...)")
        check(!niSrc.contains(".custom(\"Roboto\"") && !niSrc.contains(".custom(\"Roboto Mono\""),
              "#707 MiniNIClassicView no longer calls .custom(\"Roboto\" / \"Roboto Mono\", ...).weight(...)")
        check(!niSrc.contains("line = line + Text("),
              "#707 MiniNIClassicView replaces deprecated macOS 26 Text + Text with AttributedString")
        check(settingsSrc.contains("showsIndicators: true") && settingsSrc.contains(".scrollIndicators(.visible, axes: .vertical)"),
              "#707 FIRSTDSSettingsPage enables a real vertical scrollbar indicator")
    }

    // ===== 7. [P2] aiControlLocked UI 禁用对齐（MiniNIClassicView / FIRSTDSMainPage / Settings / Gamepads） =====
    do {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("mds-polish-ai-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let (aiModel, ipc, pendingDone) = makePolishAILockedModel(dir: dir)
        defer {
            _ = aiModel.cutOffAI()
            ipc?.close()
            _ = pendingDone.wait(timeout: .now() + 2.0)
        }
        check(aiModel.aiControlLocked && !aiModel.enabled && !aiModel.practiceActive,
              "#707 AI lock fixture activates aiControlLocked while manually disabled and not in Practice")

        // 添加两支手柄以便验证 Gamepads 上移/下移按钮因 aiControlLocked 禁用
        let padA = HIDDeviceSnapshot(
            uniqueID: "ai-pad-a", name: "Pad A", vendorID: 0x054C, productID: 0x0CE6,
            axes: [0, 0], axisUsages: [0x30, 0x31], buttons: 0, buttonCount: 8, povs: [],
            isXbox: false, mode: .directInput,
            polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false)
        )
        let padB = HIDDeviceSnapshot(
            uniqueID: "ai-pad-b", name: "Pad B", vendorID: 0x045E, productID: 0x028E,
            axes: [0, 0], axisUsages: [0x30, 0x31], buttons: 0, buttonCount: 8, povs: [],
            isXbox: true, mode: .directInput,
            polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false)
        )
        aiModel.joystickSlots = [JoystickSlot(index: 0, device: padA), JoystickSlot(index: 1, device: padB)]

        // FIRSTDSMainPage：Tele/Auto/Util/Match、Alliance Station 在 aiControlLocked 下全部拒绝交互。
        let firstMainStage = RenderStage(FIRSTDSMainPage(model: aiModel), width: 400, height: 200)
        defer { firstMainStage.close() }
        // 点击 Auto 与 Match 格（内容区相对 FIRSTDSMainPage：Auto 在 (372, 139)，Match 在 (372, 175)）均被锁定拒绝。
        aiModel.setMode(.teleoperated)
        let oldFirstMode = aiModel.mode
        firstMainStage.click(x: 372, y: 139)
        check(aiModel.mode == oldFirstMode, "#707 FIRSTDSMainPage Auto tile refuses mode switch while aiControlLocked")
        firstMainStage.click(x: 372, y: 175)
        check(!aiModel.practiceActive, "#707 FIRSTDSMainPage Match tile refuses Practice while aiControlLocked")
        for title in ["Tele", "Auto", "Util"] {
            let helpTexts = axNodes(in: firstMainStage.hosting) {
                axAttr($0, "accessibilityLabel") as? String == title
                    || axAttr($0, "accessibilityTitle") as? String == title
            }.compactMap { axAttr($0, "accessibilityHelp") as? String }
            check(helpTexts.contains(aiModel.enableExplanation),
                  "#707 FIRSTDSMainPage \(title) exposes AI lock explanation tooltip while aiControlLocked")
        }
        let matchHelps = axNodes(in: firstMainStage.hosting) {
            axAttr($0, "accessibilityLabel") as? String == "Match"
                || axAttr($0, "accessibilityTitle") as? String == "Match"
        }.compactMap { axAttr($0, "accessibilityHelp") as? String }
        check(matchHelps.contains(aiModel.practiceStartRefusal),
              "#707 FIRSTDSMainPage Match exposes AI lock refusal tooltip while aiControlLocked")
        // FIRSTDSPicker 刻意不用 .disabled（以保留官方中灰 0x696969 底色），用实图取色验证禁用外观（Alliance Station 在相对坐标 x=279...394, y=54...86）
        if let mainAILockedBmp = firstMainStage.capture() {
            let mainAILockedPx = PixelPage(bitmap: mainAILockedBmp)
            check(mainAILockedPx.near(340, 70, 0x696969),
                  "#707 FIRSTDSMainPage renders Alliance Station in disabled gray (0x696969) while aiControlLocked")
        } else {
            check(false, "#707 FIRSTDSMainPage renders offscreen while aiControlLocked")
        }

        // FIRSTDSGamepadPage：Move Down 在 aiControlLocked 下视觉压暗（0.42 不透明度）且点击不交换槽位。
        let unlockedPadModel = makePolishModel(suiteSuffix: "gamepad-unlocked")
        unlockedPadModel.joystickSlots = aiModel.joystickSlots
        let unlockedPadStage = RenderStage(FIRSTDSGamepadPage(model: unlockedPadModel), width: 390, height: 190)
        defer { unlockedPadStage.close() }
        let gamepadStage = RenderStage(FIRSTDSGamepadPage(model: aiModel), width: 390, height: 190)
        defer { gamepadStage.close() }
        if let unlockedBmp = unlockedPadStage.capture(), let lockedBmp = gamepadStage.capture() {
            // Move Down 方块位于相对坐标 x=40...79, y=0...40：未锁定时图标接近纯白（>0.85），AI 锁定时压暗（<0.75）
            let unlockedPx = PixelPage(bitmap: unlockedBmp)
            let lockedPx = PixelPage(bitmap: lockedBmp)
            let iconRect = CGRect(x: 48, y: 8, width: 24, height: 24)
            let unlockedBright = unlockedPx.hasPixel(in: iconRect) { max($0.0, max($0.1, $0.2)) > 0.85 }
            let lockedBright = lockedPx.hasPixel(in: iconRect) { max($0.0, max($0.1, $0.2)) > 0.85 }
            check(unlockedBright && !lockedBright,
                  "#707 FIRSTDSGamepadPage visually dims Move Down button while aiControlLocked")
        } else {
            check(false, "#707 FIRSTDSGamepadPage renders unlocked and aiControlLocked bitmaps")
        }
        let orderBefore = aiModel.joystickSlots.map(\.uniqueID)
        gamepadStage.click(x: 60, y: 20)
        check(aiModel.joystickSlots.map(\.uniqueID) == orderBefore,
              "#707 FIRSTDSGamepadPage Move Down does not reorder slots while aiControlLocked")

        // FIRSTDSSettingsPage：Restart Robot Code 与 Reboot Robot 在 aiControlLocked 下禁用。
        let settingsStage = RenderStage(FIRSTDSSettingsPage(model: aiModel), width: 390, height: 190)
        defer { settingsStage.close() }
        let rebootNodes = axNodes(in: settingsStage.hosting) {
            (axAttr($0, "accessibilityTitle") as? String == "Reboot Robot"
                || axAttr($0, "accessibilityLabel") as? String == "Reboot Robot")
        }
        check(!rebootNodes.isEmpty && rebootNodes.allSatisfy { axEnabled($0) != true },
              "#707 FIRSTDSSettingsPage disables Reboot Robot while aiControlLocked")

        // MiniNIClassicView：模式行与 Team Station 在 aiControlLocked 下均禁用且暴露 AI 锁定提示。
        let niStage = RenderStage(MiniNIClassicView(model: aiModel, flow: DriverStationWindowFlow()),
                                  width: 1026, height: 200)
        defer { niStage.close() }
        for title in ["TeleOperated", "Autonomous", "Test", "Team Station"] {
            let matching = axNodes(in: niStage.hosting) {
                axAttr($0, "accessibilityLabel") as? String == title
                    || axAttr($0, "accessibilityTitle") as? String == title
            }
            let helps = matching.compactMap { axAttr($0, "accessibilityHelp") as? String }
            check(helps.contains(aiModel.enableExplanation),
                  "#707 MiniNIClassicView \(title) exposes AI lock explanation while aiControlLocked")
        }
        let niPracticeHelps = axNodes(in: niStage.hosting) {
            axAttr($0, "accessibilityLabel") as? String == "Practice"
                || axAttr($0, "accessibilityTitle") as? String == "Practice"
        }.compactMap { axAttr($0, "accessibilityHelp") as? String }
        check(niPracticeHelps.contains(aiModel.practiceStartRefusal),
              "#707 MiniNIClassicView Practice exposes AI lock refusal while aiControlLocked")
        let niModeBefore = aiModel.mode
        niStage.click(x: 100, y: 50)
        check(aiModel.mode == niModeBefore && !aiModel.practiceActive,
              "#707 MiniNIClassicView refuses mode switch and Practice clicks while aiControlLocked")
    }
}
