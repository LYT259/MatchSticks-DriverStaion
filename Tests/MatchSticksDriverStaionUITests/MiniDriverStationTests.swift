import AppKit
import SwiftUI
import DSCore

// MARK: Mini Driver Station（2026-11-23）行为测试
//
// 覆盖：① 窗口声明守卫（标准标题栏、原生红绿灯位置、宽默认尺寸、可调窗口）；
// ② 主窗口工具区入口位置（trailing 工具区，不压侧栏分割线）；
// ③ 两套官方界面的真实 @2x 渲染（FRC Driver Station / FIRST Driver Station 按各自截图取色，宽屏与窄屏）；
// ④ 标题栏急停 / 复位急停（真实按钮、锁存后宽度不变、第二下不解除急停）；
// ⑤ 窗口切换决策与永不无窗保证（纯状态 + 真实 NSWindow 应用层 + 真实 willClose 事件）；
// ⑥ 机器人刷新反馈（真模型动作 + 旋转状态可结束/可再次触发/拒绝不空转）。

@MainActor
func miniDriverStationTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
                            includeWindowedPresenter: Bool = true) {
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
              miniSource.contains("Button(tr(\"权限与帮助\"), action: openPermissions)"),
          "the shared Mini gate notice provides full-length guidance and a permission-help action")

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
    check(niSource.contains("MiniEnableGateNotice(model: model, openPermissions: openPermissions)"),
          "the FRC Driver Station messages panel shows the gate explanation without one-line truncation")
    // 官方界面里没有鼠标急停键：两套界面都不在内容区放，急停在标题栏（见 miniEStopControlTests）。
    check(!niSource.contains("triggerEstop") && !niSource.contains("resetEstop"),
          "the FRC Driver Station content area adds no E-Stop control that the official page does not have")
    var firstImplementation = miniSource
    for file in ["FIRSTDSMainPage", "FIRSTDriverStationView", "FIRSTDSReportingPage", "FIRSTDSLogPage"] {
        firstImplementation += source("Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/\(file).swift")
    }
    check(["macStatus.batteryPercent", "macStatus.systemCPUPercent", "enabledElapsed", "livePracticeDisplay",
           "robotStatus", "joystickSlots", "model.alliance", "model.teamNumber", "commConnected",
           "errorMessages", "dsEvents"].allSatisfy(niSource.contains),
          "the FRC Driver Station reference exposes real Team/status lights/enabled time/PC metrics, Alliance and messages")
    check(["batteryHistory", "Canvas", "model.mode", "model.alliance", "model.teamNumber",
           "commState", "model.joystickSlots", "errorMessages", "stdoutLines", "RobotCANTelemetry(model).utilization",
           "versionEntries", "macCPUHistory"].allSatisfy(firstImplementation.contains),
          "the FIRST Driver Station reference exposes real mode, Alliance, Team/IP, link lights, chart and report data")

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
    check(appSource.contains("WindowChromeControls(windowFlow: windowFlow, updates: updates)") &&
          appSource.contains(".padding(.horizontal, 24).padding(.top, 20)"),
          "the mini entry / update badge / Star are mounted inset inside the main header row with unified margins")
    windowChromeAccessoryTests(check)

    // ===== ③b 窗口重入（审查修复）：共享 flow 绑定必须保留真实 openMini 兜底 =====
    check(miniSource.contains("openMini: { openWindow(id: \"mini\") }"),
          "MiniView keeps the real openWindow(id: \"mini\") fallback in its flow binding")
    check(!miniSource.contains("openMini: {}"),
          "MiniView never overwrites the shared flow binding with an empty mini opener")

    // ===== ④ 真实渲染：两套官方界面按各自截图取色 =====
    miniDriverStationRenderTests(check)
    miniReferenceStyleRenderTests(check)
    miniNarrowReferenceStyleRenderTests(check)

    // ===== ④b 标题栏的急停 / 复位急停 =====
    miniEStopControlTests(check)

    // ===== ⑤ 窗口切换决策（纯状态，可注入）=====
    miniDriverStationWindowFlowTests(check)

    // ===== ⑤b Mini 窗口挂载回调：切换到 Mini 的收尾以它为准 =====
    miniWindowAttachHandoffTests(check)

    // ===== ⑥ 真实 NSWindow 应用层：隐藏/恢复/关闭事件（永不无窗）=====
    if includeWindowedPresenter {
        miniDriverStationPresenterTests(check)
    }
    miniFloatingWindowTests(check)

    // ===== ⑦ 刷新反馈与模型动作 =====
    miniDriverStationRefreshTests(check)
}

// MARK: - 渲染（真实离屏窗口 @2x 取图）
//
// 直接渲染布局内核 MiniConsoleBar（不含 @ObservedObject 语言壳——那会让 ImageRenderer
// 整块退化为占位图）。两套界面里都有 TimelineView，ImageRenderer 渲染不出来，所以用离屏窗口取图。

/// FRC Driver Station 风格不随窗口宽度变化的五个区块：图标栏、模式清单、中间卡、队伍列、右侧标签栏。
/// `connected`：连上机器人后 Communications 灯转绿，消息面板里不再有没连接时的 44004。
@MainActor
private func checkFRCDriverStationFixedAreas(_ p: PixelPage, check: @MainActor (@autoclosure () -> Bool, String) -> Void,
                                             width: CGFloat, connected: Bool = false) {
    // 取样点都落在纯色底上：图标栏取 (6,100) 而不是图标所在的 (16,100)，指示条在竖条正中 x 34…37。
    check(p.near(6, 100, 0x393939) && p.near(35.5, 25, 0x01D3FF),
          "the FRC Driver Station rail is the official gray with the cyan Operation indicator")
    // 图标栏：标签从 y 6 到 192，上下各两道边线；行高 36 / 37 / 37 / 36 / 36，行间 1pt 暗边。
    check(p.near(6, 3, 0x2A2A2A) && p.near(6, 4.5, 0x191919) && p.near(6, 5.5, 0x363636)
              && p.near(6, 6.5, 0x393939) && p.near(6, 191.5, 0x393939)
              && p.near(6, 192.5, 0x373737) && p.near(6, 193.5, 0x181818) && p.near(6, 195, 0x2A2A2A),
          "the rail tiles span y 6…192 between the official two-line edges")
    check(p.near(6, 42.5, 0x161616) && p.near(6, 80.5, 0x161616)
              && p.near(6, 118.5, 0x161616) && p.near(6, 155.5, 0x161616),
          "rail tiles are 36 / 37 / 37 / 36 / 36 high with 1pt separators")
    check(p.near(32.5, 60, 0x474747) && p.near(35.5, 60, 0x515151) && p.near(35.5, 8, 0x2A2A2A),
          "the 1pt divider and the tapered strip sit between the tiles and the background")
    check(p.near(190, 28, 0x2D2D2D) && p.near(190, 51, 0x4B4B4B) && p.near(220, 30, 0x464646),
          "TeleOperated is the sunken selected row on the raised unselected rows")
    check(p.near(62, 130, 0x4B4B4B) && p.near(204, 130, 0x2D2D2D),
          "Enable is raised gray and Disable is sunken")
    check(p.hasColor(0x003300, in: CGRect(x: 62, y: 138, width: 66, height: 28))
              && p.hasColor(0xFF0000, in: CGRect(x: 138, y: 138, width: 70, height: 28)),
          "Enable reads dark green while it cannot enable and Disable reads red")
    check(p.near(240, 100, 0x464646) && p.near(340, 14, 0x454545) && p.near(400, 55, 0x464646),
          "the middle card is the official gray with the darker elapsed-time box")
    // 模式卡与时间卡共用一个外框：x 46…446、y 4…194，2pt 立体边框（上左深、右下较浅），中间 x 229 一条分隔线。
    check(p.near(46.5, 100, 0x252525) && p.near(47.5, 100, 0x101010)
              && p.near(100, 4.5, 0x252525) && p.near(100, 5.5, 0x121212)
              && p.near(444.5, 100, 0x383838) && p.near(445.5, 100, 0x2C2C2C)
              && p.near(100, 192.5, 0x3F3F3F) && p.near(100, 193.5, 0x2D2D2D)
              && p.near(229.5, 100, 0x2D2D2D) && p.near(229.5, 10, 0x464646),
          "the mode and middle cards share one frame with the official 2pt border and a 1pt divider")
    check(p.near(338.5, 68.5, 0x282828) && p.near(338.5, 91.5, 0x282828) && p.near(400, 150, 0x4B4B4B),
          "PC Battery and PC CPU % bars and the Team Station box carry the official 1pt border")
    if connected {
        check(p.near(590, 82, 0x2EDC00) && p.near(590, 100, 0xFF1400),
              "once the link is up Communications turns green while Robot Code stays red without robot code")
    } else {
        check(p.near(590, 82, 0xFF1400) && p.near(590, 100, 0xFF1400) && p.near(590, 117, 0xFF1400),
              "Communications / Robot Code / Joysticks are red without a robot")
    }
    check(p.hasColor(0xFFFFFF, in: CGRect(x: 470, y: 144, width: 130, height: 44)),
          "the status text reads the official No Robot … line in white")
    // 下沉底色取面板右缘内侧（文字排不到的地方），窄屏下也落在面板里；外框 x 615…右缘 982 处是同样的 2pt 边框。
    check(p.near(621, 20, 0x464646) && p.near(width - 53, 150, 0x2D2D2D)
              && p.near(615.5, 100, 0x252525) && p.near(616.5, 100, 0x101010)
              && p.near(width - 45.5, 100, 0x383838) && p.near(width - 44.5, 100, 0x2C2C2C),
          "the messages panel has the official 2pt border, frame and sunken message area")
    if !connected, width >= 1026 {
        // 使能条件没满足时消息区顶上先排本应用的「权限与帮助」提示，44004 在它下面：搜整个消息区。
        let content = CGRect(x: 625, y: 33, width: width - 617 - 62, height: 154)
        check(p.hasColor(0xFFDB44, in: content) && p.hasColor(0x24B1FF, in: content),
              "the messages panel shows the official 44004 warning in yellow and cyan")
    }
    check(p.near(width - 26, 5, 0x5D1111) && p.near(width - 34, 120, 0x515151)
              && p.near(width - 16, 50, 0x393939) && p.near(width - 33.5, 65, 0x01D3FF),
          "the close button, tab strip and cyan Messages indicator match the official colors at the right edge")
    // 右缘：关闭键左侧的描边和偏灰的红、标签栏上下的边线和行间暗边。
    check(p.near(width - 36.5, 15, 0x1D1D1D) && p.near(width - 35.5, 15, 0x643D3D) && p.near(width - 36, 35, 0x2A2A2A)
              && p.near(width - 36.5, 100, 0x1D1D1D) && p.near(width - 37.5, 100, 0x2A2A2A),
          "the close button has the official dark outline and gray-red band beside the tab strip outline")
    check(p.near(width - 16, 37.5, 0x191919) && p.near(width - 16, 38.5, 0x363636)
              && p.near(width - 16, 89.5, 0x171717) && p.near(width - 16, 141.5, 0x171717)
              && p.near(width - 16, 192.5, 0x373737) && p.near(width - 16, 193.5, 0x181818),
          "the tab column has the official two-line edges and 1pt separators")
}

/// FIRST Driver Station 风格的安全控件：整页比 1280 窄时等比缩小，取色区域跟着缩。
@MainActor
private func checkFIRSTDriverStationSafetyAreas(_ p: PixelPage, scale: CGFloat,
                                                check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    func area(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x * scale, y: y * scale, width: w * scale, height: h * scale)
    }
    check(p.hasColor(0xFF0000, in: area(470, 10, 20, 155)),
          "the FIRST Driver Station status column shows red link lights without a robot")
    check(p.hasColor(0x1658B0, in: area(733, 122, 51, 34)),
          "the Tele tile is the official blue")
    check(p.hasColor(0x8B0000, in: area(575, 121, 149, 72)) && p.hasColor(0xFFFFFF, in: area(600, 148, 100, 22)),
          "the big Disabled button is dark red with white text")
    check(p.hasColor(0x1572DC, in: area(0, 2, 40, 47)) && p.hasColor(0x1572DC, in: area(1240, 2, 40, 47)),
          "both rails carry the official blue indicator")
}

@MainActor
private func miniDriverStationRenderTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // FRC Driver Station：照官方截图的局面——没连机器人、12363、Red 1，窗口宽 1026。
    let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.mini.frcds").defaults,
                        persistenceEnabled: false)
    model.teamNumber = 12363
    model.setAlliance(.red1)
    model.dsEvents = []
    guard let bitmap = renderedRetina(MiniConsoleBar(model: model, flow: DriverStationWindowFlow(),
                                                      refresh: RobotRefreshFlow())
                                        .frame(width: 1026, height: 200),
                                      width: 1026, height: 200) else {
        check(false, "the FRC Driver Station page renders into a 2052×400 bitmap")
        return
    }
    dumpReplicaBitmap(bitmap, name: "frc-ds-operation-1026x200@2x")
    check(bitmap.pixelsWide == 2052 && bitmap.pixelsHigh == 400,
          "the FRC Driver Station page bitmap is 2052×400 pixels (the official 1026×200 content at 2x)")
    checkFRCDriverStationFixedAreas(PixelPage(bitmap: bitmap), check: check, width: 1026)
}

@MainActor
private func miniReferenceStyleRenderTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // 宽屏 1280：FRC 版多出来的宽度全给消息面板；FIRST 版正好是官方的整页宽度。
    let width = 1280, height = 200
    for style in MiniReferenceStyle.allCases {
        let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.mini-style-render").defaults,
                            persistenceEnabled: false)
        model.miniReferenceStyle = style
        model.teamNumber = 8810
        model.commState = .connected(host: "10.88.10.2")
        model.batteryVolts = 12.25
        model.batteryHistory = [11.8, 12.1, 12.25]
        guard let bitmap = renderedRetina(MiniConsoleBar(model: model, flow: DriverStationWindowFlow(),
                                                          refresh: RobotRefreshFlow())
                                            .frame(width: CGFloat(width), height: CGFloat(height)),
                                          width: width, height: height) else {
            check(false, "\(style.rawValue) renders into a \(width)×\(height) bitmap")
            continue
        }
        dumpReplicaBitmap(bitmap, name: "\(style.rawValue)-\(width)x\(height)@2x")
        let pixels = PixelPage(bitmap: bitmap)
        switch style {
        case .niClassic:
            checkFRCDriverStationFixedAreas(pixels, check: check, width: CGFloat(width), connected: true)
            // 消息区右缘内侧（文字排不到的地方）仍然是下沉底色：多出来的宽度确实给了消息面板。
            check(pixels.near(CGFloat(width) - 53, 150, 0x2D2D2D) && pixels.near(980, 20, 0x464646),
                  "at 1280 the extra width goes to the messages panel, which still ends before the tab strip")
        case .firstModern:
            checkFIRSTDriverStationSafetyAreas(pixels, scale: 1, check: check)
            check(pixels.hasColor(0x008000, in: CGRect(x: 471, y: 40, width: 16, height: 16)),
                  "the DS link light is green once the link is up")
        }
    }
}

@MainActor
private func miniNarrowReferenceStyleRenderTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // 窄屏：FRC 版最窄就是主窗口的下限 768，只收窄消息面板；FIRST 版在 736 整页等比缩小，所有控件都还在。
    for style in MiniReferenceStyle.allCases {
        let width: CGFloat = style == .niClassic ? 768 : 736, height: CGFloat = 200
        let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.mini-narrow").defaults,
                            persistenceEnabled: false)
        model.miniReferenceStyle = style
        model.teamNumber = 12363
        model.dsEvents = []
        guard let bitmap = renderedRetina(MiniConsoleBar(model: model, flow: DriverStationWindowFlow(),
                                                          refresh: RobotRefreshFlow())
                                            .frame(width: width, height: height),
                                          width: Int(width), height: Int(height)) else {
            check(false, "\(style.rawValue) renders at the \(Int(width))pt narrow-screen width")
            continue
        }
        dumpReplicaBitmap(bitmap, name: "\(style.rawValue)-\(width)x\(height)@2x")
        let pixels = PixelPage(bitmap: bitmap)
        switch style {
        case .niClassic:
            checkFRCDriverStationFixedAreas(pixels, check: check, width: width)
            check(pixels.near(700, 20, 0x464646) && pixels.near(width - 53, 150, 0x2D2D2D),
                  "at the 768pt minimum the FRC Driver Station page keeps every block and shrinks only the messages panel")
        case .firstModern:
            checkFIRSTDriverStationSafetyAreas(pixels, scale: width / 1280, check: check)
        }
    }
}

// MARK: - 标题栏的急停 / 复位急停（真实按钮 + 宽度恒定）
//
// 两套官方界面都没有鼠标急停键（急停走空格）。Mini 标题栏放一个备用入口：急停锁存后急停键本身
// 不可点，复位是旁边另一个位置的「复位急停」键，同一个键不会被点第二下就解除急停。

@MainActor
private func miniEStopControlTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.mini-estop").defaults,
                        persistenceEnabled: false, globalStopTap: TestStopTap())
    func fittingWidth() -> CGFloat { NSHostingView(rootView: MiniEStopControl(model: model)).fittingSize.width }
    let idleWidth = fittingWidth()
    check(idleWidth > 120 && idleWidth < 260,
          "the title bar E-Stop control stays narrow (\(idleWidth)pt)")
    guard let idle = renderedRetina(MiniEStopControl(model: model).frame(width: 300, height: 28, alignment: .leading),
                                    width: 300, height: 28) else {
        check(false, "the idle title bar E-Stop control renders")
        return
    }
    dumpReplicaBitmap(idle, name: "mini-estop-idle@2x")
    let idlePixels = PixelPage(bitmap: idle)
    check(idlePixels.near(5, 14, 0xFF453A) && (idlePixels.alpha(x: 5, y: 14) ?? 0) > 0.95
              && !idlePixels.hasColor(0xEDEDF0, in: CGRect(x: 74, y: 4, width: 92, height: 20)),
          "while idle the E-Stop key is bright red and no reset key is drawn")

    // 急停键在左端，复位键在它右边 8pt 处、宽 100：两处的中心由控件总宽算出来。
    let eStopWidth = idleWidth - MiniEStopControl.resetGap - MiniEStopControl.resetWidth
    let eStopCenter = CGPoint(x: eStopWidth / 2, y: 14)
    let resetCenter = CGPoint(x: eStopWidth + MiniEStopControl.resetGap + MiniEStopControl.resetWidth / 2, y: 14)
    let stage = RenderStage(MiniEStopControl(model: model).frame(width: 300, height: 28, alignment: .leading),
                            width: 300, height: 28)
    defer { stage.close() }
    stage.click(x: eStopCenter.x, y: eStopCenter.y)
    check(model.estopEngaged, "the title bar E-Stop is a real button that latches E-Stop")
    check(abs(fittingWidth() - idleWidth) < 0.5,
          "the title bar control keeps the same width before and after E-Stop latches (\(idleWidth) → \(fittingWidth())pt)")
    guard let latched = stage.capture() else {
        check(false, "the latched title bar control renders")
        return
    }
    dumpReplicaBitmap(latched, name: "mini-estop-latched@2x")
    let latchedPixels = PixelPage(bitmap: latched)
    check((latchedPixels.alpha(x: 5, y: 14) ?? 1) < 0.7,
          "a latched E-Stop key is dimmed instead of staying clickable-looking")
    check(latchedPixels.hasColor(0xEDEDF0, in: CGRect(x: 74, y: 4, width: 92, height: 20)),
          "the separate Reset E-Stop key appears beside the latched E-Stop key")
    stage.click(x: eStopCenter.x, y: eStopCenter.y)
    check(model.estopEngaged, "pressing the E-Stop key again does nothing: it never unlatches on a second press")
    stage.click(x: resetCenter.x, y: resetCenter.y)
    check(!model.estopEngaged, "the separate Reset E-Stop key unlatches E-Stop")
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
    let mini = makeDriverStationTestWindow(identifier: NSUserInterfaceItemIdentifier("mini"))
    let main = makeDriverStationTestWindow(identifier: NSUserInterfaceItemIdentifier("placeholder-main"))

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
    let first = makeDriverStationTestWindow(identifier: NSUserInterfaceItemIdentifier("placeholder-a"))
    let hosting = NSHostingView(rootView: identity)
    first.contentView = hosting
    settleUI(0.15)
    check(first.identifier == identifier, "attaching WindowIdentity stamps its identifier onto the host window")
    check(attachedWindows.count == 1 && attachedWindows.first === first,
          "the attach callback fires exactly once and hands over the real window (fired \(attachedWindows.count))")
    let second = makeDriverStationTestWindow(identifier: NSUserInterfaceItemIdentifier("placeholder-b"))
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
    let window = makeDriverStationTestWindow(identifier: NSUserInterfaceItemIdentifier("MatchSticksDriverStaion.test.chrome-window"))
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
func miniDriverStationPresenterTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let previousActivationPolicy = NSApplication.shared.activationPolicy()
    NSApplication.shared.setActivationPolicy(.prohibited)
    defer { NSApplication.shared.setActivationPolicy(previousActivationPolicy) }

    // ===== A. 窗口重入安全（审查修复）：Mini 场景窗口不存在时绝不先隐藏主窗 =====
    // macOS 14+ 不保证已关闭的 SwiftUI 场景窗口残留在 NSApp.windows——本测试进程
    // 此刻没有任何 Mini 标识窗口，等价于「关闭后被系统回收」的再次进入。
    check(NSApp.windows.first { $0.identifier == DriverStationWindowPresenter.miniWindowIdentifier } == nil,
          "precondition: no stale mini window exists before the re-entry scenarios")
    let mainWindow = makeDriverStationTestWindow(identifier: DriverStationWindowPresenter.mainWindowIdentifier)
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
        let lateMini = UITestHostWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1280, height: 228),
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
    check(mainWindow.isVisible, "fixture main window starts visible")

    let flow = DriverStationWindowFlow()
    var miniOpenCount = 0
    flow.perform = { effect in
        DriverStationWindowPresenter.apply(effect, openMini: {
            miniOpenCount += 1
            let window = makeDriverStationTestWindow(identifier: DriverStationWindowPresenter.miniWindowIdentifier)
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
                ?? makeDriverStationTestWindow(identifier: DriverStationWindowPresenter.miniWindowIdentifier)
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
private func makeDriverStationTestWindow(identifier: NSUserInterfaceItemIdentifier) -> NSWindow {
    let window = UITestHostWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: 320),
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
    check(refreshModel.dsEvents.contains { $0.text.hasSuffix(tx("已请求重新搜索机器人")) },
          "requesting a re-search is logged where the operator can see it")
    refreshModel.commState = .connected(host: "127.0.0.1")
    check(!refreshModel.refreshRobotConnection(),
          "refresh while connected does not claim a re-search")
    check(refreshCalls == 1,
          "refresh while connected does not touch the live control link")
    check(refreshModel.dsEvents.contains { $0.text.hasSuffix(tx("已连接机器人，无需刷新；刷新仅在未连接时重新搜索。")) },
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
