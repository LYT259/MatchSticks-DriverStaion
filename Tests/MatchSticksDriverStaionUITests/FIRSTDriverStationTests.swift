import AppKit
import SwiftUI
import DSCore

// MARK: - FIRST Driver Station 界面（Mini 的 firstModern 样式）
//
// ① 读数格式与状态框 / 计时器 / 电压 / OpMode 文字 / 坐标轴刻度（纯函数）；
// ② 随包字体登记（Roboto、Roboto Mono 取得到）；
// ③ 真实离屏窗口 @2x 渲染整页，按官方截图取色：图标栏、卡片、模式格、大按钮、图例；
//    设置 MATCHSTICKS_UI_DUMP_DIR 后把渲染图存盘，供和官方截图并排目检；
// ④ 源码守卫：Mini 按样式切到 FIRSTDriverStationView、标题栏右端有界面样式切换与返回按钮。

@MainActor
func firstDriverStationTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // ===== ① 读数 =====
    check(FIRSTDSReadout.stateLines(mode: .autonomous, enabled: false, estop: false) == ("Autonomous", "Disabled"),
          "the state box reads Autonomous Disabled for a disabled autonomous robot")
    check(FIRSTDSReadout.stateLines(mode: .teleoperated, enabled: true, estop: false).state == "Enabled",
          "the state box reads Enabled while the robot is enabled")
    check(FIRSTDSReadout.stateLines(mode: .test, enabled: true, estop: true).state == "E-Stopped",
          "an E-Stop wins over Enabled in the state box")
    check(FIRSTDSReadout.timerDigits(practiceRemaining: 4.2, enabledElapsed: 90) == "005",
          "during a practice phase the timer shows remaining seconds rounded up")
    check(FIRSTDSReadout.timerDigits(practiceRemaining: nil, enabledElapsed: 63.9) == "063",
          "while enabled outside a practice the timer shows elapsed enabled seconds")
    check(FIRSTDSReadout.timerDigits(practiceRemaining: nil, enabledElapsed: nil) == "000",
          "the timer is 000 when nothing is running")
    check(FIRSTDSReadout.voltage(13.66, connected: true) == "13.66V" &&
              FIRSTDSReadout.voltage(13.66, connected: false) == "— V" &&
              FIRSTDSReadout.voltage(.nan, connected: true) == "— V",
          "voltage formats as 12.34V when connected and a dash otherwise")
    let autoMode = MRCOpModeInfo(name: "Auto Mode 3", group: "Auto", description: "", hash: 3,
                                 textColor: 0xFF00FF00, backgroundColor: 0xFF202020)
    check(FIRSTDSReadout.opModeLabel(autoMode) == "Green: Auto Mode 3",
          "an OpMode reads as its color name followed by its name")
    check(FIRSTDSReadout.colorName(argb: 0xFF008000) == "Dark Green" &&
              FIRSTDSReadout.colorName(argb: 0xFF00FFFF) == "Cyan" &&
              FIRSTDSReadout.colorName(argb: 0xFFFFD700) == "Gold" &&
              FIRSTDSReadout.colorName(argb: 0xFFFFFFFF) == "White",
          "OpMode text colors snap to the nearest named color")
    check(FIRSTDSReadout.stationLabel(.red1) == "Red 1" && FIRSTDSReadout.stationLabel(.blue3) == "Blue 3",
          "alliance stations use the official Red 1 … Blue 3 spelling")
    let expectedBatteryAxis = [0.0, 1.6, 3.2, 4.8, 6.4, 8, 9.6, 11.2, 12.8, 14.4, 16]
    check(FIRSTDSReadout.batteryAxisValues.count == expectedBatteryAxis.count
              && zip(FIRSTDSReadout.batteryAxisValues, expectedBatteryAxis).allSatisfy { abs($0 - $1) < 1e-9 },
          "the left axis is indexed from the bottom: 0 up to 16 in steps of 1.6")
    check(FIRSTDSReadout.percentAxisValues == Array(stride(from: 0.0, through: 100.0, by: 10.0)),
          "the right axis is indexed from the bottom: 0 up to 100 in steps of 10")
    check(FIRSTDSReadout.axisText(16) == "16" && FIRSTDSReadout.axisText(14.4) == "14.4" && FIRSTDSReadout.axisText(8) == "8",
          "whole axis values drop the decimal like the official labels")
    let line = FIRSTDSReadout.polyline([0, 8, 16], in: CGRect(x: 10, y: 20, width: 100, height: 50), range: 0...16)
    check(line == [CGPoint(x: 10, y: 70), CGPoint(x: 60, y: 45), CGPoint(x: 110, y: 20)],
          "polyline spreads samples across the width and maps the value range onto the height")
    check(FIRSTDSReadout.polyline([1], in: .zero, range: 0...1).isEmpty,
          "a single sample draws no line")

    // ===== ② 随包字体 =====
    AppFonts.registerBundled()
    for name in ["Roboto-Regular", "Roboto-Medium", "Roboto-Bold", "RobotoMono-Regular"] {
        check(AppFonts.isAvailable(postScriptName: name), "bundled font \(name) is registered and resolvable")
    }
    for file in ["Roboto-Regular", "Roboto-Medium", "Roboto-Bold", "RobotoMono-Variable"] {
        check(AppFonts.resourceURL(file, "ttf") != nil, "bundled font file \(file).ttf ships in the resource bundle")
    }

    // ===== ③ 整页 @2x 渲染，按官方截图取色 =====
    let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.firstds").defaults,
                        persistenceEnabled: false, globalStopTap: TestStopTap())
    model.protocolKind = .mrc
    model.teamNumber = 1
    model.commState = .connected(host: "10.0.100.5")
    model.batteryVolts = 13.66
    model.setMode(.autonomous)
    model.setAlliance(.blue1)
    model.opModes = [
        MRCOpModeInfo(name: "Auto Mode 3", group: "Auto", description: "", hash: 3, textColor: 0xFF00FF00),
        MRCOpModeInfo(name: "Tele Op Mode 2", group: "Teleop", description: "", hash: 5, textColor: 0xFF00FFFF),
        MRCOpModeInfo(name: "Util Mode 1", group: "Utility", description: "", hash: 7, textColor: 0xFFFFFF00),
    ]
    // 官方窗口内容区 1250×194.5；这里按我们的 200pt 高渲染，宽度取官方窗口宽以便逐块对照。
    guard let page = renderedRetina(FIRSTDriverStationView(model: model, flow: DriverStationWindowFlow(),
                                                            refresh: RobotRefreshFlow())
                                        .frame(width: 1250, height: 200),
                                    width: 1250, height: 200) else {
        check(false, "the FIRST Driver Station page renders into a 2500×400 bitmap")
        return
    }
    dumpBitmapIfRequested(page, name: "first-ds-page-1250x200@2x")
    check(page.pixelsWide == 2500 && page.pixelsHigh == 400, "the page bitmap is 2500×400 pixels")
    // 取色点一律落在纯色底上（避开图标和文字）。坐标是 pt，原点在窗口内容区左上角。
    func near(_ x: CGFloat, _ y: CGFloat, _ hex: UInt32, tolerance: Double = 0.04) -> Bool {
        guard let c = page.colorAt(x: Int(x * 2), y: Int(y * 2)) else { return false }
        return abs(Double(c.redComponent) - Double((hex >> 16) & 0xFF) / 255) <= tolerance
            && abs(Double(c.greenComponent) - Double((hex >> 8) & 0xFF) / 255) <= tolerance
            && abs(Double(c.blueComponent) - Double(hex & 0xFF) / 255) <= tolerance
    }
    check(near(6, 8, 0xAA1111), "the selected left rail tile is the official red")
    check(near(6, 58, 0x555555), "an unselected left rail tile is the official gray")
    check(near(1244, 8, 0xAA1111) && near(1244, 58, 0x555555),
          "the right rail shows the chart pane selected in red on top, gray below")
    check(near(293, 100, 0x181818), "the content background is the official near-black")
    check(near(337, 10, 0x2B2B2B), "the status card uses the official card gray")
    check(near(350, 26.7, 0x008000), "a connected communications bar is the official green")
    check(near(350, 75.2, 0xFF0000), "the joysticks bar is red when no gamepad is present")
    check(near(393, 9, 0x464646), "the refresh square uses the official control gray")
    // 模式格：#2B2B2B 卡片里留 5pt 边，内部才是灰格（692–807.5 × 10–82），Match 占右下角。
    check(near(800, 76, 0xAA1111), "the Match quadrant is red")
    check(near(700, 14, 0x555555) && near(800, 14, 0x555555) && near(700, 76, 0x555555),
          "the Tele / Auto / Util quadrants are gray with no extra highlight")
    check(near(689.5, 46, 0x2B2B2B) && near(750, 47.5, 0x2B2B2B) == false,
          "the mode grid is a card with a 5pt inset around the tiles")
    check(near(604, 165, 0x555555), "the Enable button is gray while disabled")
    check(near(795, 165, 0x8B0000), "the Disabled button is dark red while disabled")
    check(near(1000, 100, 0x2B2B2B), "the chart card fills the remaining width in the card gray")

    func hasColor(_ hex: UInt32, in rect: CGRect, tolerance: Double = 0.05) -> Bool {
        for px in stride(from: Int(rect.minX * 2), to: Int(rect.maxX * 2), by: 1) {
            for py in stride(from: Int(rect.minY * 2), to: Int(rect.maxY * 2), by: 1) {
                guard let c = page.colorAt(x: px, y: py) else { continue }
                if abs(Double(c.redComponent) - Double((hex >> 16) & 0xFF) / 255) <= tolerance,
                   abs(Double(c.greenComponent) - Double((hex >> 8) & 0xFF) / 255) <= tolerance,
                   abs(Double(c.blueComponent) - Double(hex & 0xFF) / 255) <= tolerance {
                    return true
                }
            }
        }
        return false
    }
    // 「Auto Mode 3⟶Tele Op Mode 2」在电压 / 状态卡片正下方（白字），不能压到 OpMode 下拉框上。
    check(hasColor(0xFFFFFF, in: CGRect(x: 538, y: 90, width: 200, height: 14)),
          "the Auto⟶Tele OpMode line sits right under the battery / state cards")
    // 取第二个下拉框里文字与箭头之间的空白，以及框内上边的空白。
    check(near(250, 98, 0x0E0E0E) && near(150, 82, 0x0E0E0E),
          "the Auto⟶Tele OpMode line does not overlap the OpMode dropdowns")
    // 坐标轴最上面一格的刻度值以顶边格线为垂直中心，上半截要画得出来（不被画布裁掉）。
    // 顶边格线在内容区 y=23.5；它上方 18–22.5pt 之间应有刻度值的灰字，格线本身也要在 23.5。
    check(hasColor(0x8C8C8C, in: CGRect(x: 826, y: 18, width: 26, height: 4.5)) &&
              hasColor(0x8C8C8C, in: CGRect(x: 1175, y: 18, width: 26, height: 4.5)),
          "the topmost axis labels are not clipped by the top of the plot")
    // 顶边格线是一条 0.75pt 的抗锯齿线：只要求它落在内容区 y 23–25 之间（卡片顶边 5 + 18.5 ± 1）。
    func gridlineSitsAtTopEdge() -> Bool {
        let x = Int(1000 * 2)
        return (46...50).contains { y in
            guard let c = page.colorAt(x: x, y: y) else { return false }
            return abs(Double(c.redComponent) - 0x2B / 255) > 0.05
        }
    }
    check(gridlineSitsAtTopEdge(), "the plot's top gridline stays 18.5pt below the chart card's top edge")

    let deniedTap = TestStopTap(enabled: false)
    deniedTap.permissionGranted = false
    let deniedModel = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.firstds-denied").defaults,
                              persistenceEnabled: false, globalStopTap: deniedTap)
    deniedModel.commState = .connected(host: "127.0.0.1")
    guard let deniedPage = renderedRetina(FIRSTDriverStationView(model: deniedModel, flow: DriverStationWindowFlow(),
                                                                 refresh: RobotRefreshFlow())
                                            .frame(width: 1250, height: 200),
                                        width: 1250, height: 200),
          let deniedPixel = deniedPage.colorAt(x: 2000, y: 20) else {
        check(false, "the FIRST gate-denied page renders for its visible explanation")
        return
    }
    dumpBitmapIfRequested(deniedPage, name: "first-ds-gate-denied-1250x200@2x")
    check(abs(Double(deniedPixel.redComponent) - 0x46 / 255) <= 0.04 &&
              abs(Double(deniedPixel.greenComponent) - 0x46 / 255) <= 0.04 &&
              abs(Double(deniedPixel.blueComponent) - 0x46 / 255) <= 0.04,
          "FIRST reserves a visible banner for the gate explanation instead of hiding it in a tooltip")

    // ===== ③b 其它页：手柄 / 设置 / 日志 / 告警各渲染一张（存盘供目检），并确认关键控件画出来了 =====
    let gamepad = HIDDeviceSnapshot(
        uniqueID: "test-pad", name: "DualSense Edge Wireless Controller",
        vendorID: 0x054C, productID: 0x0DF2,
        axes: [0.25, -0.5, 0, 0], axisUsages: [0x30, 0x31, 0x32, 0x35],
        buttons: 0b1011, buttonCount: 16, povs: [9000], isXbox: false, mode: .directInput,
        polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false))
    model.joystickSlots = [JoystickSlot(index: 0, device: gamepad)]
    model.dsEvents = [LogLine(id: 1, text: "[07:29:14.696] Session logging started (.dslog + .wpilog)"),
                      LogLine(id: 2, text: "[07:29:14.696] WebUI running at http://127.0.0.1:6768 (local only)")]
    var robotError = NICodec.ErrorMessage()
    robotError.timestamp = 12
    robotError.seq = 3
    robotError.errorCode = -44006
    robotError.flags = 0x01
    robotError.details = "RoboRIO log viewer: too many errors"
    model.errorMessages = [robotError]
    for (name, page) in [
        ("first-ds-gamepad", AnyView(FIRSTDSGamepadPage(model: model))),
        ("first-ds-settings", AnyView(FIRSTDSSettingsPage(model: model))),
        ("first-ds-log", AnyView(FIRSTDSLogPage(model: model))),
        ("first-ds-alerts", AnyView(FIRSTDSAlertsPage(model: model))),
    ] {
        guard let bitmap = renderedRetina(page.frame(width: 1250, height: 200), width: 1250, height: 200) else {
            check(false, "\(name) renders into a 2500×400 bitmap")
            continue
        }
        dumpBitmapIfRequested(bitmap, name: name + "-1250x200@2x")
        var nonBackground = 0
        for x in stride(from: 0, to: 2500, by: 8) {
            for y in stride(from: 0, to: 400, by: 8) {
                if let c = bitmap.colorAt(x: x, y: y),
                   abs(Double(c.redComponent) - 0x18 / 255) > 0.02 || abs(Double(c.greenComponent) - 0x18 / 255) > 0.02 {
                    nonBackground += 1
                }
            }
        }
        check(nonBackground > 200, "\(name) draws its controls (\(nonBackground) non-background samples)")
    }

    // ===== ④ 源码守卫 =====
    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) -> String {
        (try? String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let miniSource = source("Sources/MatchSticksDriverStaion/Views/MiniView.swift")
    let appSource = source("Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift")
    let mainSource = source("Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSMainPage.swift")
    check(mainSource.contains("struct FIRSTDSEnableGateNotice") &&
              mainSource.contains(".fixedSize(horizontal: false, vertical: true)") &&
              mainSource.contains("openPermissions") &&
              mainSource.contains("help: model.enableActionExplanation") &&
              mainSource.contains(".disabled(!model.canStartPractice)") &&
              mainSource.contains(".help(model.canStartPractice ? tr(\"开始练习赛\") : model.practiceStartRefusal)"),
          "FIRST Enable and Match expose the real refusal, full-length guidance and permission navigation")
    check(mainSource.contains("disabled: model.estopEngaged, help: tr(\"急停\"),\n                                action: model.triggerEstop)") &&
              mainSource.components(separatedBy: "model.resetEstop()").count == 2 &&
              mainSource.contains("noticeButton(tr(\"复位急停\")) { model.resetEstop() }"),
          "the FIRST E-Stop square only ever triggers; resetting lives on its own control in the gate notice")
    check(mainSource.contains("estop: model.estopEngaged || model.remoteEstopReported)"),
          "the FIRST state box reads E-Stopped for a remote E-Stop too")
    check(!miniSource.isEmpty && !appSource.isEmpty, "FIRST Driver Station tests load their source fixtures")
    check(miniSource.contains("case .firstModern:") &&
              miniSource.contains("FIRSTDriverStationView(model: model, flow: flow, refresh: refresh)"),
          "the FIRST Driver Station style renders the replica view")
    check(miniSource.contains("struct MiniChromeControls") &&
              miniSource.contains("selection: $model.miniReferenceStyle") &&
              miniSource.contains("windowFlow.send(.returnToMainTapped)"),
          "the Mini title bar controls switch the UI style and return to the full station")
    check(appSource.contains("MiniChromeControls(model: model, windowFlow: windowFlow)") &&
              appSource.contains("AppFonts.registerBundled()"),
          "the Mini scene mounts the title bar controls and the app registers the bundled fonts")
    check(FileManager.default.fileExists(atPath: repositoryRoot.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/Views/MiniFIRSTModernView.swift").path) == false,
        "the placeholder FIRST Modern view is retired")
}

/// 真实离屏窗口按 2x 渲染（1pt = 2px），固定深色外观：FIRST Driver Station 界面只有深色。
@MainActor
private func renderedRetina<V: View>(_ view: V, width: Int, height: Int) -> NSBitmapImageRep? {
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    let hosting = NSHostingView(rootView: view)
    window.contentView = hosting
    window.orderFront(nil)
    hosting.layoutSubtreeIfNeeded()
    window.layoutIfNeeded()
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2,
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

@MainActor
private func dumpBitmapIfRequested(_ bitmap: NSBitmapImageRep, name: String) {
    guard let dir = ProcessInfo.processInfo.environment["MATCHSTICKS_UI_DUMP_DIR"], dir.hasPrefix("/"),
          let png = bitmap.representation(using: .png, properties: [:]) else { return }
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
}
