import AppKit
import SwiftUI
import DSCore

// MARK: - FIRST Driver Station 界面（Mini 的 firstModern 样式）
//
// ① 读数与格式（纯函数）：状态卡、计时器、电压、CAN / DS 行、站位、坐标轴刻度、折线；
// ② 随包字体登记（Roboto、Roboto Mono 取得到）；
// ③ 真实离屏窗口 @2x 渲染整页（官方内容区 1280×200），按官方截图取色：图标栏、状态列、
//    卡片、大红键、模式格、图表；设置 MATCHSTICKS_UI_DUMP_DIR 后存盘供并排目检；
// ④ 点图标栏切到其余七页，各渲染一张整页；
// ⑤ 源码守卫：Mini 按样式切到 FIRSTDriverStationView，标题栏右端有急停 / 复位、样式切换与返回按钮。

@MainActor
func firstDriverStationTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // ===== ① 读数 =====
    func condition(estop: Bool = false, remoteEstop: Bool = false, watchdog: Bool = true, brownout: Bool = false,
                   connected: Bool = false, radio: Bool = false, hasCode: Bool = false, starting: Bool = false,
                   enabled: Bool = false, robotEnabled: Bool = false, mode: NIMode = .teleoperated) -> FIRSTDSReadout.Condition {
        FIRSTDSReadout.condition(estop: estop, remoteEstop: remoteEstop, watchdogHealthy: watchdog, brownout: brownout,
                                 connected: connected, radioReachable: radio, hasCode: hasCode, codeStarting: starting,
                                 enabled: enabled, robotEnabled: robotEnabled, mode: mode)
    }
    check(condition() == .noRadio, "no link and no radio reads No Radio Connection")
    check(condition(radio: true) == .noRobot, "a reachable radio with a silent robot reads No Robot Connection")
    check(condition(connected: true) == .noRobotCode, "a connected robot without code reads No Robot Code")
    check(condition(connected: true, starting: true) == .waitingForRobotCode, "code that is still starting reads Waiting For Robot Code")
    check(condition(connected: true, hasCode: true, enabled: true) == .running(.teleoperated, enabled: false),
          "an enable request the robot has not confirmed yet still reads Disabled")
    check(condition(connected: true, hasCode: true, enabled: true, robotEnabled: true, mode: .autonomous) == .running(.autonomous, enabled: true),
          "a confirmed enable reads the current mode and Enabled")
    check(condition(estop: true, connected: true, hasCode: true, enabled: true) == .emergencyStopped,
          "E-Stop outranks every other condition")
    check(condition(remoteEstop: true) == .robotEStopped, "an E-Stop reported by the robot reads Robot E-Stopped")
    check(condition(watchdog: false, connected: true, hasCode: true) == .watchdog, "an unfed watchdog outranks the link lights")
    check(condition(brownout: true, connected: true, hasCode: true) == .brownedOut, "a brownout outranks the link lights")
    check(FIRSTDSReadout.stateLines(for: .noRadio) == ("No Radio", "Connection")
              && FIRSTDSReadout.stateLines(for: .noRobotCode) == ("No Robot Code", "")
              && FIRSTDSReadout.stateLines(for: .emergencyStopped) == ("Emergency", "Stopped")
              && FIRSTDSReadout.stateLines(for: .robotEStopped) == ("Robot", "E-Stopped")
              && FIRSTDSReadout.stateLines(for: .watchdog) == ("Watchdog", "Not Fed")
              && FIRSTDSReadout.stateLines(for: .brownedOut) == ("Browned Out", ""),
          "the state card uses the official two-line wording")
    check(FIRSTDSReadout.stateLines(for: .running(.teleoperated, enabled: false)) == ("TeleOperated", "Disabled")
              && FIRSTDSReadout.stateLines(for: .running(.autonomous, enabled: true)) == ("Autonomous", "Enabled")
              && FIRSTDSReadout.stateLines(for: .running(.test, enabled: false)) == ("Utility", "Disabled"),
          "the state card names modes TeleOperated / Autonomous / Utility")
    check(FIRSTDSReadout.timerText(practiceRemaining: nil, enabledElapsed: nil) == "0:00"
              && FIRSTDSReadout.timerText(practiceRemaining: 4.2, enabledElapsed: 90) == "0:05"
              && FIRSTDSReadout.timerText(practiceRemaining: nil, enabledElapsed: 63.9) == "1:03"
              && FIRSTDSReadout.timerText(practiceRemaining: .nan, enabledElapsed: nil) == "0:00",
          "the timer reads m:ss: practice time remaining rounds up, enabled time rounds down")
    check(FIRSTDSReadout.voltage(nil, connected: false) == " 0.00V"
              && FIRSTDSReadout.voltage(13.66, connected: true) == " 13.66V"
              && FIRSTDSReadout.voltage(9.5, connected: true) == "  9.50V"
              && FIRSTDSReadout.voltage(.nan, connected: true) == " 0.00V",
          "voltage is six characters wide with two decimals and  0.00V without a robot")
    check(FIRSTDSReadout.canLines(bus0: RobotCANUtilization(percent: 37)) == ["CAN: 0: 37   1: -   2: -", "      3: -   4: -"]
              && FIRSTDSReadout.canLines(bus0: nil).first == "CAN: 0: -   1: -   2: -",
          "the Reporting page lists bus 0 utilization and dashes for the buses the NI protocol does not report")
    check(FIRSTDSReadout.dsLines(batteryPercent: 95, cpuPercent: 15.4, memoryUsedPercent: 70)
              == ["DS:  BATT: 95% CPU: 15%", "     MEM: 70%"]
              && FIRSTDSReadout.dsLines(batteryPercent: nil, cpuPercent: nil, memoryUsedPercent: nil)
              == ["DS:  BATT: N/A CPU: N/A", "     MEM: N/A"],
          "the Reporting page lists this Mac's battery, CPU and memory in the official layout")
    check(FIRSTDSReadout.memoryUsedPercent(totalBytes: 16, usedBytes: 8) == 50
              && FIRSTDSReadout.memoryUsedPercent(totalBytes: 0, usedBytes: 8) == nil,
          "memory usage is the used share of physical memory")
    check(FIRSTDSReadout.stationLabel(.red1) == "Red 1" && FIRSTDSReadout.stationLabel(.blue3) == "Blue 3",
          "alliance stations use the official Red 1 … Blue 3 spelling")
    let expectedBatteryAxis = [0.0, 1.6, 3.2, 4.8, 6.4, 8, 9.6, 11.2, 12.8, 14.4, 16]
    check(FIRSTDSReadout.batteryAxisValues.count == expectedBatteryAxis.count
              && zip(FIRSTDSReadout.batteryAxisValues, expectedBatteryAxis).allSatisfy { abs($0 - $1) < 1e-9 },
          "the chart's left axis runs 0 up to 16 in steps of 1.6")
    check(FIRSTDSReadout.percentAxisValues == Array(stride(from: 0.0, through: 100.0, by: 10.0))
              && FIRSTDSReadout.axisText(16) == "16" && FIRSTDSReadout.axisText(14.4) == "14.4" && FIRSTDSReadout.axisText(8) == "8",
          "the chart's right axis runs 0 up to 100 in steps of 10 and whole values drop the decimal")
    let line = FIRSTDSReadout.polyline([0, 8, 16], in: CGRect(x: 10, y: 20, width: 100, height: 50), range: 0...16)
    check(line == [CGPoint(x: 10, y: 70), CGPoint(x: 60, y: 45), CGPoint(x: 110, y: 20)],
          "polyline spreads samples across the width with the last sample at the right edge and maps values onto the height")
    check(FIRSTDSReadout.polyline([1], in: .zero, range: 0...1).isEmpty, "a single sample draws no line")

    // ===== ② 随包字体 =====
    AppFonts.registerBundled()
    for name in ["Roboto-Regular", "Roboto-Medium", "Roboto-Bold", "RobotoMono-Regular"] {
        check(AppFonts.isAvailable(postScriptName: name), "bundled font \(name) is registered and resolvable")
    }

    canConsumptionTests(check)

    // ===== ③ 整页 @2x 渲染，按官方 alpha-8 截图取色 =====
    // 官方截图的局面：没连机器人，No Radio Connection，0.00V，0:00，队伍 12363，Red 1。
    let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.firstds").defaults,
                        persistenceEnabled: false, globalStopTap: TestStopTap())
    model.teamNumber = 12363
    model.setMode(.teleoperated)
    model.setAlliance(.red1)
    model.dsEvents = []
    let stage = RenderStage(FIRSTDriverStationView(model: model, flow: DriverStationWindowFlow(), refresh: RobotRefreshFlow()),
                            width: 1280, height: 200)
    guard let page = stage.capture() else {
        check(false, "the FIRST Driver Station page renders into a 2560×400 bitmap")
        stage.close()
        return
    }
    dumpReplicaBitmap(page, name: "first-ds-opmodes-graph-1280x200@2x")
    check(page.pixelsWide == 2560 && page.pixelsHigh == 400, "the page bitmap is 2560×400 pixels (the official 1280×200 content at 2x)")
    // 取色点一律落在纯色底上（避开图标和文字）。坐标是 pt，原点在窗口内容区左上角。
    let pixels = PixelPage(bitmap: page)
    // 左图标栏：选中的 OpModes 是蓝图标加右缘的蓝色指示条，没选中的是白图标，都没有底色。
    check(pixels.near(6, 44, 0x181818) && pixels.near(38.5, 25, 0x1572DC),
          "the selected left rail tile carries the official blue indicator on the window background")
    check(pixels.hasPixel(in: CGRect(x: 6, y: 6, width: 30, height: 38)) { $0.2 > 0.6 && $0.0 < 0.3 }
              && pixels.hasPixel(in: CGRect(x: 6, y: 56, width: 30, height: 38)) { min($0.0, min($0.1, $0.2)) > 0.7 },
          "the selected rail icon is blue and the unselected ones are white")
    // 中间状态列。
    check(pixels.near(447, 190, 0x2B2B2B) && pixels.near(505, 9, 0x2B2B2B)
              && pixels.near(676, 9, 0x2B2B2B) && pixels.near(503, 54, 0x2B2B2B),
          "the status, battery, state and timer areas use the official card gray")
    check(pixels.near(479, 48, 0x008000) && pixels.near(479, 73.5, 0xFF0000) && pixels.near(479, 176, 0xFF0000),
          "DS is green while Radio Ping and Gamepad are red without a robot")
    check(pixels.hasColor(0xFFFFFF, in: CGRect(x: 600, y: 12, width: 64, height: 16)),
          "the battery card reads  0.00V without a robot")
    check(pixels.hasColor(0xFFFFFF, in: CGRect(x: 680, y: 8, width: 155, height: 36)),
          "the state card reads No Radio Connection")
    check(pixels.hasColor(0xFFFFFF, in: CGRect(x: 540, y: 52, width: 82, height: 38))
              && pixels.hasColor(0xFFFFFF, in: CGRect(x: 650, y: 52, width: 60, height: 38)),
          "the timer reads 0:00 and the team card reads the team number")
    // Alliance Station 下拉：近黑底、浅灰描边；Not Ready 灰、大红键暗红。
    check(pixels.near(790, 70, 0x0E0E0E) && pixels.near(719.5, 70, 0xC8C8C8),
          "the alliance dropdown is the official near-black field with a light border")
    check(pixels.near(505, 128, 0x555555) && pixels.near(580, 128, 0x8B0000),
          "Not Ready is gray and the big button is dark red while disabled")
    check(pixels.hasColor(0xFFFFFF, in: CGRect(x: 600, y: 148, width: 100, height: 22)),
          "the big button reads Disabled")
    // 模式格：Tele 蓝色，其余灰。
    check(pixels.near(736, 125, 0x1658B0) && pixels.near(834, 125, 0x555555)
              && pixels.near(736, 189, 0x555555) && pixels.near(834, 189, 0x555555),
          "the Tele tile is the official blue and Auto / Util / Match are gray")
    // 左页 OpModes：TeleOperated 下拉是近黑带描边，没有 OpMode 的两组是中灰。
    check(pixels.near(212, 10, 0x464646) && pixels.near(200, 60, 0x0E0E0E) && pixels.near(45.25, 71, 0xC8C8C8),
          "the OpModes page has the collapse square and a lit TeleOperated dropdown")
    check(pixels.near(200, 118, 0x696969) && pixels.near(200, 172, 0x696969),
          "the Autonomous and Utility dropdowns are gray while the robot reports no OpModes")
    check(pixels.near(250, 100, 0x2B2B2B)
              && pixels.hasPixel(in: CGRect(x: 285, y: 24, width: 40, height: 6)) { $0.2 > 0.6 && $0.0 < 0.3 },
          "the Display | Alerts card is card gray and the selected tab is underlined in blue")
    // 右页 Graph 与右图标栏。
    check(pixels.near(850, 100, 0x2B2B2B) && pixels.hasColor(0xFFFF00, in: CGRect(x: 900, y: 5, width: 56, height: 20)),
          "the chart card is card gray with the yellow Battery legend")
    check(pixels.near(1241.5, 25, 0x1572DC) && pixels.near(1260, 60, 0x181818),
          "the selected right rail tile carries its blue indicator at the leading edge")

    // 没连接机器人时拒绝原因写在状态卡里，右页上不盖说明条。
    check(pixels.near(850, 10, 0x2B2B2B), "the graph page stays uncovered while the refusal is already in the state card")

    // ===== ④ 点图标栏切页，其余七页各渲染一张 =====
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
    model.macCPUHistory = [MacCPUHistorySample(timestamp: Date(timeIntervalSinceNow: -2), systemPercent: 12, loads: []),
                          MacCPUHistorySample(timestamp: Date(), systemPercent: 30, loads: [])]
    // 图标栏每格 50pt 高：左栏 x 20，右栏 x 1260；第 n 格中心在 y 25 + 50n。
    let pages: [(label: String, tile: (CGFloat, CGFloat), name: String, probe: (PixelPage) -> Bool)] = [
        ("Gamepads", (20, 75), "first-ds-gamepads-graph", { $0.near(70, 130, 0x2B2B2B) && $0.hasPixel(in: CGRect(x: 183, y: 58, width: 245, height: 130)) { $0.1 > 0.45 && $0.1 > $0.0 + 0.1 && $0.1 > $0.2 + 0.1 } }),
        ("Settings", (20, 125), "first-ds-settings-graph", { $0.near(100, 30, 0x0E0E0E) && $0.near(230, 32, 0x696969) }),
        ("Reporting", (20, 175), "first-ds-reporting-graph", { $0.near(403, 167, 0x3C3C3C) && $0.near(300, 120, 0x2B2B2B) }),
        ("Logs", (1260, 75), "first-ds-opmodes-logs", { $0.near(900, 100, 0x2B2B2B) && $0.near(1200, 160, 0x2B2B2B) }),
        ("Display and Alerts", (1260, 125), "first-ds-opmodes-display-alerts", { $0.near(1050, 60, 0x2B2B2B) }),
        ("Camera", (1260, 175), "first-ds-opmodes-camera", { $0.near(993, 156, 0x555555) && $0.hasPixel(in: CGRect(x: 905, y: 57, width: 270, height: 16)) { $0.0 > 0.7 && $0.1 < 0.3 && $0.2 < 0.4 } }),
    ]
    for page in pages {
        stage.click(x: page.tile.0, y: page.tile.1)
        guard let bitmap = stage.capture() else {
            check(false, "\(page.label) renders into a 2560×400 bitmap")
            continue
        }
        dumpReplicaBitmap(bitmap, name: page.name + "-1280x200@2x")
        let shot = PixelPage(bitmap: bitmap)
        check(page.probe(shot), "\(page.label) draws its own content in the official colors")
    }
    // 安全：全局停机键没就绪时点 Match 格起不了练习赛。格子不靠 .disabled 压暗（底色要是官方的灰），
    // 拒绝发生在模型里并记一条日志——所以既查练习没起来，也查日志多了这条拒绝原因（证明点击真的落到了格子上）。
    stage.close()
    // 上面那个模型装的是可用的测试停机键（门开着，点下去就真的起练习赛），所以另起一个停机键不可用的模型来点。
    // 通信先置为已连接：未连接是更靠前的拒绝原因，下一步单独验。
    let gated = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.firstds-match").defaults,
                        persistenceEnabled: false, globalStopTap: TestStopTap(enabled: false))
    gated.commState = .connected(host: "127.0.0.1")
    gated.dsEvents = []
    let matchStage = RenderStage(FIRSTDriverStationView(model: gated, flow: DriverStationWindowFlow(), refresh: RobotRefreshFlow()),
                                 width: 1280, height: 200)
    matchStage.click(x: 834, y: 189)
    check(!gated.stopGateAllowsEnable && !gated.practiceActive && gated.dsEvents.count == 1
              && gated.dsEvents.last?.text.hasSuffix(gated.globalStopExplanation) == true,
          "the Match tile refuses to start a practice while the global stop gate is not ready, and logs why")
    // 未连接：日志写的是连接原因，和 Enable 按钮上的说明同一顺序。
    gated.commState = .idle
    gated.dsEvents = []
    matchStage.click(x: 834, y: 189)
    check(!gated.practiceActive && gated.dsEvents.count == 1
              && gated.dsEvents.last?.text.hasSuffix(tr("拒绝开始练习：%@", tr("先在「连接」页配置机器人。"))) == true,
          "the Match tile refuses to start a practice without a robot and logs the connection reason")
    matchStage.close()

    // ===== ⑤ 源码守卫 =====
    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) -> String {
        (try? String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let miniSource = source("Sources/MatchSticksDriverStaion/Views/MiniView.swift")
    let appSource = source("Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift")
    let mainSource = source("Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSMainPage.swift")
    check(!miniSource.isEmpty && !appSource.isEmpty && !mainSource.isEmpty,
          "FIRST Driver Station tests load their source fixtures")
    check(mainSource.contains("struct FIRSTDSEnableGateNotice") &&
              mainSource.contains(".fixedSize(horizontal: false, vertical: true)") &&
              mainSource.contains("openPermissions") &&
              mainSource.contains(".help(model.enableActionExplanation)") &&
              mainSource.contains("guard !(practiceRunning || model.enabled) else { return }") &&
              mainSource.contains(".accessibilityRespondsToUserInteraction(model.canStartPractice)") &&
              mainSource.contains(".help(model.canStartPractice ? tr(\"开始练习赛\") : model.practiceStartRefusal)"),
          "FIRST Enable and Match expose the real refusal, full-length guidance and permission navigation")
    // 急停与复位：这一页没有鼠标急停键，大红键在锁存时只是状态。页面里不得出现任何复位调用，
    // 否则点一下就解除锁存；远端急停与本地锁存同样读 E-Stopped。
    check(!mainSource.contains("model.resetEstop()"),
          "the FIRST main page never resets the E-Stop latch from a click")
    check(mainSource.contains("} else if !estopLatched {") &&
              mainSource.contains(".disabled(!model.enabled && (!readyToEnable || estopLatched))"),
          "the FIRST big key stays state-only while an E-Stop is latched")
    check(mainSource.contains("private var estopLatched: Bool { model.estopEngaged || model.remoteEstopReported }") &&
              mainSource.contains("remoteEstop: model.remoteEstopReported"),
          "the FIRST state readout merges a remote E-Stop with the local latch")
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

// MARK: - 渲染与取色工具（FIRST 与 FRC Driver Station 两套界面共用）

/// 真实离屏窗口按 2x 渲染（1pt = 2px），固定深色外观：两套官方界面都只有深色。
@MainActor
func renderedRetina<V: View>(_ view: V, width: Int, height: Int) -> NSBitmapImageRep? {
    let stage = RenderStage(view, width: width, height: height)
    defer { stage.close() }
    return stage.capture()
}

/// 常驻的不可见离屏舞台：不调用 orderFront、不移到屏幕外，同一个不可见窗口可反复取 2x 位图与进程内点击。
@MainActor
final class RenderStage<V: View> {
    let window: OffscreenBitmapWindow
    let hosting: NSHostingView<V>
    let width: Int
    let height: Int

    init(_ view: V, width: Int, height: Int) {
        self.width = width
        self.height = height
        Self.enableAccessibility()
        let size = CGSize(width: width, height: height)
        window = OffscreenBitmapWindow(size: size, styleMask: [.borderless], appearance: .darkAqua, scale: 2)
        hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()
    }

    private static func enableAccessibility() {
        NSApplication.shared.finishLaunching()
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        guard NSApp.responds(to: selector) else { return }
        _ = NSApp.perform(selector, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
    }

    private static func axAttribute(_ element: AnyObject, _ getter: String) -> Any? {
        let selector = NSSelectorFromString(getter)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }

    private static func axFrame(_ element: AnyObject) -> CGRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard element.responds(to: selector) else { return .zero }
        typealias FrameIMP = @convention(c) (AnyObject, Selector) -> CGRect
        return unsafeBitCast(element.method(for: selector), to: FrameIMP.self)(element, selector)
    }

    private static func axPress(_ element: AnyObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard element.responds(to: selector) else { return false }
        typealias PressIMP = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(element.method(for: selector), to: PressIMP.self)(element, selector)
    }

    private func pressableNode(atTopLeftPoint target: CGPoint) -> AnyObject? {
        // 不可见窗口原点在 (0, 0)，AppKit 左下角坐标系下 y = height - target.y。
        // SwiftUI 的 accessibilityFrame 实测使用与 window.frame 一致的左下角坐标（原点在左下角，y 向上）。
        let appKitPoint = CGPoint(x: window.frame.minX + target.x,
                                  y: window.frame.minY + CGFloat(height) - target.y)
        let pressSel = NSSelectorFromString("accessibilityPerformPress")
        var best: (node: AnyObject, area: CGFloat)? = nil
        func visit(_ object: Any, depth: Int) {
            guard depth < 60 else { return }
            let element = object as AnyObject
            if element.responds(to: pressSel) {
                let frame = Self.axFrame(element)
                if frame.width > 0 && frame.height > 0 && frame.contains(appKitPoint) {
                    let area = frame.width * frame.height
                    if best == nil || area <= best!.area {
                        best = (element, area)
                    }
                }
            }
            for child in Self.axAttribute(element, "accessibilityChildren") as? [Any] ?? [] {
                visit(child, depth: depth + 1)
            }
        }
        visit(hosting, depth: 0)
        return best?.node
    }

    func capture() -> NSBitmapImageRep? {
        guard !window.isVisible else { return nil }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * 2, pixelsHigh: height * 2,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        rep.size = NSSize(width: width, height: height)
        hosting.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: 2, y: 2)
        hosting.displayIgnoringOpacity(NSRect(x: 0, y: 0, width: width, height: height), in: ctx)
        NSGraphicsContext.restoreGraphicsState()
        guard OffscreenBitmapContentCheck.inspect(rep).hasVisibleContent else { return nil }
        return rep
    }

    /// 在内容区坐标 (x, y)（原点在左上角）通过进程内无障碍树命中该位置的可按按钮并执行 press，
    /// 无需窗口上屏，也不激活应用。
    func click(x: CGFloat, y: CGFloat) {
        hosting.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        var pressed = false
        if let node = pressableNode(atTopLeftPoint: CGPoint(x: x, y: y)) {
            pressed = Self.axPress(node)
        }
        if !pressed {
            let point = NSPoint(x: x, y: CGFloat(height) - y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil,
                                                      eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                window.sendEvent(event)
            }
        }
        let deadline = Date().addingTimeInterval(0.15)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

/// 一张 @2x 渲染图。取色坐标是 pt，原点在内容区左上角。
struct PixelPage {
    let bitmap: NSBitmapImageRep

    func color(x: CGFloat, y: CGFloat) -> (Double, Double, Double)? {
        let px = Int(x * 2), py = Int(y * 2)
        guard px >= 0, py >= 0, px < bitmap.pixelsWide, py < bitmap.pixelsHigh,
              let c = bitmap.colorAt(x: px, y: py) else { return nil }
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
    }

    func matches(_ color: (Double, Double, Double)?, _ hex: UInt32, tolerance: Double) -> Bool {
        guard let color else { return false }
        return abs(color.0 - Double((hex >> 16) & 0xFF) / 255) <= tolerance
            && abs(color.1 - Double((hex >> 8) & 0xFF) / 255) <= tolerance
            && abs(color.2 - Double(hex & 0xFF) / 255) <= tolerance
    }

    func near(_ x: CGFloat, _ y: CGFloat, _ hex: UInt32, tolerance: Double = 0.04) -> Bool {
        matches(color(x: x, y: y), hex, tolerance: tolerance)
    }

    /// 离屏窗口没有不透明底：半透明像素的 RGB 不变、只有 alpha 下降，「变暗」要量它。
    func alpha(x: CGFloat, y: CGFloat) -> Double? {
        let px = Int(x * 2), py = Int(y * 2)
        guard px >= 0, py >= 0, px < bitmap.pixelsWide, py < bitmap.pixelsHigh,
              let c = bitmap.colorAt(x: px, y: py) else { return nil }
        return Double(c.alphaComponent)
    }

    /// 细线图标和文字的像素是抗锯齿出来的，到不了纯色：区域内只要有一个点满足条件就算画上了。
    func hasPixel(in rect: CGRect, matching condition: ((Double, Double, Double)) -> Bool) -> Bool {
        for x in stride(from: rect.minX, through: rect.maxX, by: 0.5) {
            for y in stride(from: rect.minY, through: rect.maxY, by: 0.5) {
                if let color = color(x: x, y: y), condition(color) { return true }
            }
        }
        return false
    }

    /// 区域内是否存在指定颜色（每 0.5pt 取一个点）。
    func hasColor(_ hex: UInt32, in rect: CGRect, tolerance: Double = 0.05) -> Bool {
        for x in stride(from: rect.minX, through: rect.maxX, by: 0.5) {
            for y in stride(from: rect.minY, through: rect.maxY, by: 0.5) {
                if matches(color(x: x, y: y), hex, tolerance: tolerance) { return true }
            }
        }
        return false
    }
}

@MainActor
func dumpReplicaBitmap(_ bitmap: NSBitmapImageRep, name: String) {
    guard let dir = ProcessInfo.processInfo.environment["MATCHSTICKS_UI_DUMP_DIR"], dir.hasPrefix("/"),
          let png = bitmap.representation(using: .png, properties: [:]) else { return }
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
}
