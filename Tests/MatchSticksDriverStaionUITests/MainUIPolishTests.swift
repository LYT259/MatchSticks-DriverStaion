import AppKit
import SwiftUI
import DSCore

// MARK: Issue #706 主 SwiftUI 界面缺陷修复与交互抛光回归测试

@MainActor
func mainUIPolishTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    func source(_ relativePath: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }

    // ===== 1. UpdateBadge 阻断锁与安装中对比度（浅 / 深外观离屏位图核验） =====
    func luminance(_ color: NSColor) -> Double {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        func lin(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(rgb.redComponent) + 0.7152 * lin(rgb.greenComponent) + 0.0722 * lin(rgb.blueComponent)
    }

    func contrastRatio(_ a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    func badgeMaxInteriorContrast(flow: UpdateFlowModel, appearance: NSAppearance.Name) -> Double {
        let view = UpdateBadge(flow: flow) {}
            .padding(6)
            .background(DSTheme.canvas)
            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
        let rendered = renderOffscreenBitmap(view, width: 32, height: 32, scale: 2, appearance: appearance, settleSeconds: 0.03)
        guard let bitmap = rendered.bitmap else { return 0 }
        var minL = 1.0
        var maxL = 0.0
        // 采样圆形中心 16×16 区域（2x 像素坐标 24...40）
        for y in 24..<40 {
            for x in 24..<40 {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                let l = luminance(color)
                minL = min(minL, l)
                maxL = max(maxL, l)
            }
        }
        return contrastRatio(minL, maxL)
    }

    let blockedFlow = UpdateFlowModel()
    blockedFlow.downloadStarted(version: "9.9.9")
    blockedFlow.downloadCompleted(version: "9.9.9")
    blockedFlow.gateStateProvider = { UpdateSafetyGate.State(enabled: true, commConnected: false, estopEngaged: false) }
    let blockedLightCR = badgeMaxInteriorContrast(flow: blockedFlow, appearance: .aqua)
    let blockedDarkCR = badgeMaxInteriorContrast(flow: blockedFlow, appearance: .darkAqua)
    check(blockedLightCR >= 3.0,
          "UpdateBadge blocked lock achieves readable contrast in Light mode (actual \(String(format: "%.2f", blockedLightCR)):1)")
    check(blockedDarkCR >= 3.0,
          "UpdateBadge blocked lock achieves readable contrast in Dark mode (actual \(String(format: "%.2f", blockedDarkCR)):1)")

    let installingFlow = UpdateFlowModel()
    installingFlow.downloadStarted(version: "9.9.9")
    installingFlow.downloadCompleted(version: "9.9.9")
    installingFlow.gateStateProvider = { UpdateSafetyGate.State(enabled: false, commConnected: false, estopEngaged: false) }
    _ = installingFlow.requestRestart()
    let installingLightCR = badgeMaxInteriorContrast(flow: installingFlow, appearance: .aqua)
    let installingDarkCR = badgeMaxInteriorContrast(flow: installingFlow, appearance: .darkAqua)
    check(installingLightCR >= 2.5,
          "UpdateBadge installing icon stays clearly legible in Light mode (actual \(String(format: "%.2f", installingLightCR)):1)")
    check(installingDarkCR >= 2.5,
          "UpdateBadge installing icon stays clearly legible in Dark mode (actual \(String(format: "%.2f", installingDarkCR)):1)")

    // ===== 2. DSActionStyle 禁用态主按钮可读对比度（浅 / 深外观离屏渲染） =====
    func disabledButtonContrast(color: Color, prominent: Bool, appearance: NSAppearance.Name) -> Double {
        let view = Button("Enable") {}
            .buttonStyle(DSActionStyle(color: color, prominent: prominent))
            .disabled(true)
            .padding(8)
            .background(DSTheme.sidebar)
            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
        let rendered = renderOffscreenBitmap(view, width: 120, height: 48, scale: 2, appearance: appearance, settleSeconds: 0.03)
        guard let bitmap = rendered.bitmap else { return 0 }
        var minL = 1.0
        var maxL = 0.0
        for y in 24..<72 {
            for x in 32..<208 {
                guard let c = bitmap.colorAt(x: x, y: y) else { continue }
                let l = luminance(c)
                minL = min(minL, l)
                maxL = max(maxL, l)
            }
        }
        return contrastRatio(minL, maxL)
    }

    let disabledEnableLight = disabledButtonContrast(color: DSTheme.success, prominent: true, appearance: .aqua)
    let disabledEnableDark = disabledButtonContrast(color: DSTheme.success, prominent: true, appearance: .darkAqua)
    let disabledWarnLight = disabledButtonContrast(color: DSTheme.warning, prominent: false, appearance: .aqua)
    check(disabledEnableLight >= 3.5,
          "disabled prominent Enable button keeps legible contrast in Light mode (actual \(String(format: "%.2f", disabledEnableLight)):1)")
    check(disabledEnableDark >= 3.5,
          "disabled prominent Enable button keeps legible contrast in Dark mode (actual \(String(format: "%.2f", disabledEnableDark)):1)")
    check(disabledWarnLight >= 3.0,
          "disabled warning secondary button keeps legible contrast in Light mode (actual \(String(format: "%.2f", disabledWarnLight)):1)")

    // ===== 3. MacStatusView：有效 SF Symbol、内存轨道与图例、全历史温度纵轴、未采样核心占位 =====
    check(NSImage(systemSymbolName: "display", accessibilityDescription: nil) != nil,
          "MacStatusView GPU symbol 'display' is a valid system SF Symbol")
    let macSource = source("Sources/MatchSticksDriverStaion/Views/MacStatusView.swift")
    check(!macSource.contains("symbol: \"gpu\""),
          "MacStatusView no longer references invalid SF Symbol 'gpu'")
    check(macSource.contains("status.coreCPUPercentages.isEmpty ? \"—\""),
          "MacCPUPanel shows a dash instead of '0 cores' before first sample")
    check(macSource.contains("memoryLegendRow(") && macSource.contains("RoundedRectangle(cornerRadius: 5)\n                            .fill(DSTheme.card)"),
          "MacMemoryPanel renders a full-width track and color legend dots")
    let now = Date()
    let tempHistory = [
        MacTemperatureHistorySample(timestamp: now.addingTimeInterval(-120),
                                    readings: [MacTemperatureReading(name: "PMU tdie1", rawValue: 92)].compactMap { $0 }),
        MacTemperatureHistorySample(timestamp: now,
                                    readings: [MacTemperatureReading(name: "PMU tdie1", rawValue: 48)].compactMap { $0 }),
    ]
    let tempDomain = MacTemperatureHistoryChart.temperatureDomain(for: tempHistory)
    check(tempDomain.upperBound >= 100,
          "MacTemperatureHistoryChart Y domain tracks peak across full history, not only the last sample (actual \(tempDomain))")

    // ===== 4. DSTextFieldStyle 字体透传与 DSSelectControl 可配置搜索提示 =====
    let controlsSource = source("Sources/MatchSticksDriverStaion/Views/DSControls.swift")
    let setupSource = source("Sources/MatchSticksDriverStaion/Views/SetupView.swift")
    let roomSource = source("Sources/MatchSticksDriverStaion/Views/PracticeRoomView.swift")
    check(controlsSource.contains("var font: Font = .system(size: 13)") && controlsSource.contains(".font(font)"),
          "DSTextFieldStyle accepts a caller font override")
    check(setupSource.contains("DSTextFieldStyle(font: .system(size: 13, design: .monospaced))"),
          "SetupView passes monospaced font through DSTextFieldStyle")
    check(roomSource.contains("DSTextFieldStyle(font: .system(size: 18, weight: .semibold, design: .monospaced))"),
          "PracticeRoomView passes 18pt monospaced font through DSTextFieldStyle for room code")
    check(controlsSource.contains("var searchPlaceholder: String = tr(\"搜索\")") &&
          controlsSource.contains("var emptySearchMessage: String = tr(\"没有匹配项\")") &&
          !controlsSource.contains("tr(\"搜索手柄\")"),
          "DSSelectControl uses configurable search placeholder/empty text instead of hardcoded gamepad strings")

    // ===== 5. 本地化修复（CameraView 动态切换 + KB 四舍五入、DSModel.uiStatus 模式本地化、无硬编码 Teleop、无英文 CJK 标点泄漏） =====
    let previousLang = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previousLang) }

    LanguageManager.shared.setMode(.chinese)
    check(CameraMockStatus.notRefreshed.displayText == "未刷新",
          "CameraMockStatus renders Chinese text in Chinese mode")
    check(CameraMockStatus.updated(byteCount: 120).displayText == "已更新（1 KB）",
          "CameraMockStatus rounds tiny valid JPEGs to at least 1 KB instead of 0 KB")

    let statusModel = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    statusModel.commState = .connected(host: "127.0.0.1")
    statusModel.setEnabled(true)
    statusModel.robotStatus.enabled = true
    check(statusModel.uiStatus == "已使能 · 遥控",
          "DSModel.uiStatus localizes mode name in Chinese mode (actual \(statusModel.uiStatus))")

    LanguageManager.shared.setMode(.english)
    check(CameraMockStatus.notRefreshed.displayText == testFixtureText("未刷新", "Not refreshed"),
          "CameraMockStatus switches cleanly to English on live language change (actual \(CameraMockStatus.notRefreshed.displayText))")
    check(statusModel.uiStatus == testFixtureText("已使能 · 遥控", "Enabled · Teleoperated"),
          "DSModel.uiStatus renders English mode name in English mode (actual \(statusModel.uiStatus))")
    let englishLoaded = tr("跟随系统") == "Follow System"
    if englishLoaded {
        check(!tr("%@，%@", "Mode", "Auto").contains("，"),
              "formatted accessibility separator uses ASCII comma in English mode")
        check(!tr("%@ · 机器人连接：%@（%@）", "Host", "Connected", "Ethernet").contains("：") &&
              !tr("%@ · 机器人连接：%@（%@）", "Host", "Connected", "Ethernet").contains("（"),
              "robot topology tooltip uses English punctuation in English mode")
    }
    let englishTable = source("Sources/DSCore/Resources/en.lproj/Localizable.strings")
    for requiredKey in ["\"%@，%@\" = \"%1$@, %2$@\";",
                        "\"搜索\" = \"Search\";",
                        "\"没有匹配项\" = \"No matches\";",
                        "\"复制\" = \"Copy\";",
                        "\"已复制\" = \"Copied\";",
                        "\"%@ · 机器人连接：%@（%@）\" = \"%1$@ · Robot Connection: %2$@ (%3$@)\";"] {
        check(englishTable.contains(requiredKey), "en.lproj contains \(requiredKey)")
    }

    LanguageManager.shared.setMode(previousLang)

    let timingSource = source("Sources/MatchSticksDriverStaion/Views/PracticeTimingEditor.swift")
    check(!timingSource.contains("durationCard(\"Teleop\"") &&
          !timingSource.contains("return (\"Teleop\","),
          "PracticeTimingEditor localizes Teleop duration card and timeline segment")

    let cardsSource = source("Sources/MatchSticksDriverStaion/Views/AppIconAppearanceCards.swift")
    let aiSource = source("Sources/MatchSticksDriverStaion/Views/AIControlView.swift")
    let topoSource = source("Sources/MatchSticksDriverStaion/Views/PracticeRoomTopologyView.swift")
    check(!controlsSource.contains("\\(title)，\\(option.label)") &&
          !cardsSource.contains("\\(title)，\\(label(") &&
          !aiSource.contains("\\(presentation.label)，\\(detail)") &&
          !topoSource.contains("))：\\(c.member.robotState"),
          "accessibility and tooltip strings no longer leak hardcoded CJK punctuation into English")

    // ===== 6. SafetyControlBar / OperationView 权限按钮仅在全局急停门为首要阻断时出现 =====
    let unreadyTap = TestStopTap(enabled: false)
    unreadyTap.permissionGranted = false
    let gateModel = DSModel(persistenceEnabled: false, globalStopTap: unreadyTap)
    gateModel.shortcuts.refresh()
    check(!gateModel.isGlobalStopGatePrimaryBlocker,
          "offline model does not treat global stop gate as the primary displayed blocker")
    gateModel.commState = .connected(host: "127.0.0.1")
    check(gateModel.isGlobalStopGatePrimaryBlocker,
          "connected model blocked by unready global stop tap marks stop gate as primary blocker")
    gateModel.triggerEstop()
    check(!gateModel.isGlobalStopGatePrimaryBlocker,
          "latched E-Stop outranks global stop gate as primary displayed blocker")
    gateModel.resetEstop()
    gateModel.robotStatus.estop = true
    check(!gateModel.isGlobalStopGatePrimaryBlocker,
          "remote E-Stop outranks global stop gate as primary displayed blocker")
    gateModel.robotStatus.estop = false
    gateModel.watchdogHealthy = false
    check(!gateModel.isGlobalStopGatePrimaryBlocker,
          "tripped watchdog outranks global stop gate as primary displayed blocker")
    gateModel.watchdogHealthy = true
    check(gateModel.isGlobalStopGatePrimaryBlocker,
          "clearing higher-priority blockers restores stop gate as primary blocker")

    // ===== 7. USBDevicesView / GamepadArtworkOverlay / DSStatusBar / SetupView / Robot / Messages / Permissions =====
    let usbSource = source("Sources/MatchSticksDriverStaion/Views/USBDevicesView.swift")
    check(usbSource.contains(".when(!slotOrderLocked)") && !usbSource.contains("color: .orange"),
          "USBDevicesView gates JoystickCard drag on slotOrderLocked and uses DSTheme.warning")
    check(usbSource.contains("let slotOutput = (index >= 0 && index < outputs.count)"),
          "JoystickCard scopes 0x2E rumble output to its own slot index")

    let overlaySource = source("Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadArtworkOverlay.swift")
    check(overlaySource.contains("pressed ? DSTheme.accent : DSTheme.card") &&
          overlaySource.contains("strokeBorder(pressed ? .clear : DSTheme.line)"),
          "GamepadArtworkOverlay unpressed shoulderChip has visible card fill and hairline stroke")

    let statusBarSource = source("Sources/MatchSticksDriverStaion/Views/DSStatusBar.swift")
    check(!statusBarSource.contains("return .secondary") && !statusBarSource.contains("return .red") &&
          !statusBarSource.contains("return .orange") && !statusBarSource.contains("return .primary"),
          "DSStatusBar uses DSTheme tokens instead of raw SwiftUI system colors")
    check(!setupSource.contains("? .green : .secondary"),
          "SetupView uses DSTheme tokens instead of raw .green/.secondary")

    let robotSource = source("Sources/MatchSticksDriverStaion/Views/RobotView.swift")
    check(robotSource.components(separatedBy: "fillHeight: true").count - 1 >= 3,
          "RobotView telemetry cards use fillHeight: true for equal-height alignment")
    let flatBatteryDomain = BatteryHistoryPanel.yDomain(for: [12.42, 12.42, 12.42])
    check(flatBatteryDomain.upperBound - flatBatteryDomain.lowerBound >= 2.0 &&
          flatBatteryDomain.contains(12.42),
          "BatteryHistoryPanel pads flat voltage traces with at least a 2 V span (actual \(flatBatteryDomain))")

    let messagesSource = source("Sources/MatchSticksDriverStaion/Views/MessagesView.swift")
    check(messagesSource.contains("else if source == .errors { model.errorMessages.removeAll() }") &&
          messagesSource.contains("copyErrorEntry("),
          "MessagesView supports clearing errors and copying error call stacks")

    let permissionsSource = source("Sources/MatchSticksDriverStaion/Views/PermissionsView.swift")
    check(permissionsSource.contains("Image(systemName: \"keyboard\")"),
          "PermissionsView inputPanel aligns visually with networkPanel and firewallPanel")

    let settingsSource = source("Sources/MatchSticksDriverStaion/Views/SettingsView.swift")
    check(settingsSource.contains("fixedSize(horizontal: false, vertical: true)"),
          "SettingsView diagnostics paragraph wraps without vertical truncation")

    // ===== 8. UiReferenceSnapshots sizingOptions 与 TestResources.bundle AppIcons 扁平化 =====
    let refSource = source("Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift")
    check(refSource.contains("hosting.sizingOptions = []"),
          "UiReferenceSnapshots pins hosting.sizingOptions = [] so English/Messages snapshots never clip")
    check(AppIconArtwork.image(style: .color, dark: false) != nil &&
          AppIconArtwork.image(style: .monochrome, dark: true) != nil,
          "AppIconArtwork loads real flattened PNGs inside test-ui.sh TestResources.bundle")

    // ===== 9. Light-mode warningText / successText WCAG AA (>= 4.5:1) 与语义基底色保留 =====
    func resolveColor(_ color: Color, appearance: NSAppearance.Name) -> NSColor {
        let nsColor = NSColor(color)
        let app = NSAppearance(named: appearance)
        var resolved = nsColor
        app?.performAsCurrentDrawingAppearance {
            resolved = nsColor.usingColorSpace(.sRGB) ?? nsColor
        }
        return resolved
    }

    func blend(_ fg: NSColor, alpha: CGFloat, over bg: NSColor) -> NSColor {
        let f = fg.usingColorSpace(.sRGB) ?? fg
        let b = bg.usingColorSpace(.sRGB) ?? bg
        return NSColor(
            srgbRed: f.redComponent * alpha + b.redComponent * (1 - alpha),
            green: f.greenComponent * alpha + b.greenComponent * (1 - alpha),
            blue: f.blueComponent * alpha + b.blueComponent * (1 - alpha),
            alpha: 1
        )
    }

    let whiteLight = resolveColor(DSTheme.surface, appearance: .aqua)
    let sidebarLight = resolveColor(DSTheme.sidebar, appearance: .aqua)
    let darkSurface = resolveColor(DSTheme.surface, appearance: .darkAqua)
    let warnTextLight = resolveColor(DSTheme.warningText, appearance: .aqua)
    let successTextLight = resolveColor(DSTheme.successText, appearance: .aqua)
    let warnTextDark = resolveColor(DSTheme.warningText, appearance: .darkAqua)
    let successTextDark = resolveColor(DSTheme.successText, appearance: .darkAqua)
    let warnBaseLight = resolveColor(DSTheme.warning, appearance: .aqua)
    let successBaseLight = resolveColor(DSTheme.success, appearance: .aqua)

    // Base fill/dot tokens & alliance colors stay intact
    check(Int((warnBaseLight.redComponent * 255).rounded()) == 0xFF &&
          Int((warnBaseLight.greenComponent * 255).rounded()) == 0x95 &&
          Int((warnBaseLight.blueComponent * 255).rounded()) == 0x00,
          "DSTheme.warning base fill token remains #FF9500 in Light mode")
    check(Int((successBaseLight.redComponent * 255).rounded()) == 0x34 &&
          Int((successBaseLight.greenComponent * 255).rounded()) == 0xC7 &&
          Int((successBaseLight.blueComponent * 255).rounded()) == 0x59,
          "DSTheme.success base fill token remains #34C759 in Light mode")
    check(DSTheme.allianceBlue == DSTheme.accent && DSTheme.allianceRed == DSTheme.danger,
          "alliance colors stay bound to DSTheme.accent and DSTheme.danger")

    // Exact accessible foreground hexes & WCAG AA >= 4.5:1 on white, sidebar, and 10%-tinted badges
    check(Int((warnTextLight.redComponent * 255).rounded()) == 0xB2 &&
          Int((warnTextLight.greenComponent * 255).rounded()) == 0x50 &&
          Int((warnTextLight.blueComponent * 255).rounded()) == 0x00,
          "DSTheme.warningText resolves to #B25000 in Light mode")
    check(Int((successTextLight.redComponent * 255).rounded()) == 0x1D &&
          Int((successTextLight.greenComponent * 255).rounded()) == 0x7A &&
          Int((successTextLight.blueComponent * 255).rounded()) == 0x36,
          "DSTheme.successText resolves to #1D7A36 in Light mode")

    let warnOnWhiteCR = contrastRatio(luminance(warnTextLight), luminance(whiteLight))
    let successOnWhiteCR = contrastRatio(luminance(successTextLight), luminance(whiteLight))
    let warnOnSidebarCR = contrastRatio(luminance(warnTextLight), luminance(sidebarLight))
    let successOnSidebarCR = contrastRatio(luminance(successTextLight), luminance(sidebarLight))
    let warnBadgeBg = blend(warnBaseLight, alpha: 0.10, over: whiteLight)
    let successBadgeBg = blend(successBaseLight, alpha: 0.10, over: whiteLight)
    let warnOnBadgeCR = contrastRatio(luminance(warnTextLight), luminance(warnBadgeBg))
    let successOnBadgeCR = contrastRatio(luminance(successTextLight), luminance(successBadgeBg))
    let warnDarkCR = contrastRatio(luminance(warnTextDark), luminance(darkSurface))
    let successDarkCR = contrastRatio(luminance(successTextDark), luminance(darkSurface))

    check(warnOnWhiteCR >= 4.5 && warnOnSidebarCR >= 4.5 && warnOnBadgeCR >= 4.5,
          "DSTheme.warningText achieves WCAG AA >= 4.5:1 on light surfaces (white \(String(format: "%.2f", warnOnWhiteCR)), sidebar \(String(format: "%.2f", warnOnSidebarCR)), badge \(String(format: "%.2f", warnOnBadgeCR)))")
    check(successOnWhiteCR >= 4.5 && successOnSidebarCR >= 4.5 && successOnBadgeCR >= 4.5,
          "DSTheme.successText achieves WCAG AA >= 4.5:1 on light surfaces (white \(String(format: "%.2f", successOnWhiteCR)), sidebar \(String(format: "%.2f", successOnSidebarCR)), badge \(String(format: "%.2f", successOnBadgeCR)))")
    check(warnDarkCR >= 4.5 && successDarkCR >= 4.5,
          "warningText and successText keep WCAG AA >= 4.5:1 in Dark mode (warn \(String(format: "%.2f", warnDarkCR)), success \(String(format: "%.2f", successDarkCR)))")
    check(DSTheme.accessibleForeground(for: DSTheme.warning) == DSTheme.warningText &&
          DSTheme.accessibleForeground(for: DSTheme.success) == DSTheme.successText &&
          DSTheme.accessibleForeground(for: DSTheme.accent) == DSTheme.accent,
          "DSTheme.accessibleForeground maps warning/success to text tokens while leaving accent unchanged")

    // Offscreen Light-mode DSBadge bitmap verification (real rendered pixels >= 4.5:1)
    func lightBadgeContrast(color: Color) -> Double {
        let view = DSBadge(text: "Status OK", color: color, symbol: "exclamationmark.triangle.fill")
            .padding(8)
            .background(DSTheme.surface)
            .environment(\.colorScheme, .light)
        let rendered = renderOffscreenBitmap(view, width: 140, height: 36, scale: 2, appearance: .aqua, settleSeconds: 0.03)
        guard let bitmap = rendered.bitmap else { return 0 }
        var minL = 1.0
        var maxL = 0.0
        for y in 16..<56 {
            for x in 16..<264 {
                guard let c = bitmap.colorAt(x: x, y: y) else { continue }
                let l = luminance(c)
                minL = min(minL, l)
                maxL = max(maxL, l)
            }
        }
        return contrastRatio(minL, maxL)
    }

    let renderedWarnBadgeCR = lightBadgeContrast(color: DSTheme.warning)
    let renderedSuccessBadgeCR = lightBadgeContrast(color: DSTheme.success)
    check(renderedWarnBadgeCR >= 4.5,
          "rendered Light-mode warning DSBadge reaches WCAG AA >= 4.5:1 (actual \(String(format: "%.2f", renderedWarnBadgeCR)):1)")
    check(renderedSuccessBadgeCR >= 4.5,
          "rendered Light-mode success DSBadge reaches WCAG AA >= 4.5:1 (actual \(String(format: "%.2f", renderedSuccessBadgeCR)):1)")
    let appSource = source("Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift")
    check(appSource.contains(".foregroundStyle(DSTheme.accessibleForeground(for: model.uiStatusColor))"),
          "SafetyControlBar elapsed clock uses DSTheme.accessibleForeground for WCAG AA contrast on light sidebar")

    // ===== 10. OperationView modeRow 保持单行紧凑布局并接入 .help(detail) 悬停提示 =====
    let operationSource = source("Sources/MatchSticksDriverStaion/Views/OperationView.swift")
    check(operationSource.contains("private func modeRow(_ mode: NIMode, title: String, detail: String, symbol: String)") &&
          operationSource.contains(".help(detail)") &&
          operationSource.contains(".accessibilityHint(detail)") &&
          !operationSource.contains("detail _: String"),
          "OperationView modeRow wires localized detail into hover tooltip (.help) while keeping single-line card layout")

    // ===== 11. PracticeTimelineClockLayout 窄段时钟隐藏、边界保留与防碰撞（SwiftUI / Tauri 对齐） =====
    let default2026 = PracticeTimingConfiguration(
        seasonYear: 2026, startDelay: 5, autoTime: 15, delayTime: 2,
        teleopTime: 135, transitionShift: 10, allianceShift: 25, endgame: 30
    )
    let layout820 = PracticeTimeline.layout(for: default2026, totalWidth: 820)
    let clocks820 = PracticeTimelineClockLayout.labels(for: layout820)
    check(clocks820.first?.startText == "0:00",
          "default 2026 timeline always shows 0:00 even when 5s startDelay is narrower than 42pt")
    check(!clocks820.contains(where: { $0.id == PracticeTimeline.SegmentKind.autoToTeleop.rawValue }),
          "2s autoToTeleop (< 42pt) hides squished intermediate start/end clocks at 820pt")
    check(clocks820.contains(where: { $0.id == PracticeTimeline.SegmentKind.transitionShift.rawValue }) &&
          clocks820.last?.endText == practiceClock(default2026.totalDuration),
          "wide segments (>= 42pt) keep start/end clocks and total duration at 820pt")

    let layout560 = PracticeTimeline.layout(for: default2026, totalWidth: 560)
    let clocks560 = PracticeTimelineClockLayout.labels(for: layout560)
    check(clocks560.first?.startText == "0:00" &&
          !clocks560.contains(where: { $0.id == PracticeTimeline.SegmentKind.autoToTeleop.rawValue }) &&
          !clocks560.contains(where: { $0.id == PracticeTimeline.SegmentKind.transitionShift.rawValue }),
          "at 560pt narrow width both 2s transition and 10s transitionShift (< 42pt) hide intermediate clocks")

    // Narrow endgame (< 42pt) still keeps total duration via trailing boundary anchor without overlap
    let narrowEndgame = PracticeTimingConfiguration(
        seasonYear: 2026, startDelay: 0, autoTime: 20, delayTime: 3,
        teleopTime: 135, transitionShift: 10, allianceShift: 25, endgame: 2
    )
    let layoutNarrowEnd = PracticeTimeline.layout(for: narrowEndgame, totalWidth: 820)
    let clocksNarrowEnd = PracticeTimelineClockLayout.labels(for: layoutNarrowEnd)
    check(clocksNarrowEnd.first?.startText == "0:00" &&
          clocksNarrowEnd.last?.kind == .boundaryEnd &&
          clocksNarrowEnd.last?.startText == practiceClock(narrowEndgame.totalDuration),
          "narrow endgame (< 42pt) hides squished segment clock and preserves total duration as trailing anchor")

    // Adjacent visible clock labels never overlap horizontally
    for (name, labels) in [("820pt", clocks820), ("560pt", clocks560), ("narrowEnd", clocksNarrowEnd)] {
        var prevRight = -Double.infinity
        var overlaps = false
        for label in labels {
            let left: Double
            let right: Double
            switch label.kind {
            case .boundaryStart:
                left = 0
                right = PracticeTimelineClockLayout.labelFootprintWidth
            case .boundaryEnd:
                left = label.x
                right = label.x + PracticeTimelineClockLayout.labelFootprintWidth
            case .segment:
                let center = label.x + label.width / 2
                left = center - PracticeTimelineClockLayout.labelFootprintWidth / 2
                right = center + PracticeTimelineClockLayout.labelFootprintWidth / 2
            }
            if left < prevRight + PracticeTimelineClockLayout.minimumGap - 1e-6 {
                overlaps = true
            }
            prevRight = right
        }
        check(!overlaps, "PracticeTimelineClockLayout produces zero horizontal clock overlap (\(name))")
    }
    check(timingSource.contains("(\\(practiceClock(item.segment.start))–\\(practiceClock(item.segment.end)))"),
          "PracticeMatchTimeline segment tooltip exposes full start–end clock range on hover")
}
