import AppKit
import SwiftUI
import Vision
import DSCore

@MainActor
func driverStationBrandTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let brandRed = NSColor.red
    let brandBlue = NSColor.blue
    checkSyntheticBrandPixels(check, brandRed: brandRed, brandBlue: brandBlue)

    NSApplication.shared.finishLaunching()
    let previousAppearance = NSApplication.shared.appearance
    defer { NSApplication.shared.appearance = previousAppearance }
    let previousPolicy = NSApplication.shared.activationPolicy()
    NSApplication.shared.setActivationPolicy(.accessory)
    defer { NSApplication.shared.setActivationPolicy(previousPolicy) }

    let light = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
        brandRed.setFill()
        rect.fill()
        return true
    }
    let dark = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
        brandBlue.setFill()
        rect.fill()
        return true
    }
    // 用自己的隔离设置域（#337）：本用例后半段会把图标样式改成单色，留在全进程共享的域里，
    // 同一个域里再跑一轮时本用例会恢复成单色、把蓝色图稿当成选中的图标。前提条件也写明：从彩色开始。
    let iconSuite = TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.brand")
    defer { iconSuite.delete() }
    let model = DSModel(settingsDefaults: iconSuite.defaults, persistenceEnabled: false)
    var dockImage: NSImage?
    model.appIconCenter.artworkLoader = { $0 == "app-icon-day" ? light : dark }
    model.appIconCenter.applier = { dockImage = $0 }
    model.iconStyle = .color
    model.iconAppearance = .light
    model.appearanceMode = .light

    let host = NSHostingView(rootView: DriverStationBrandView(model: model).background(DSTheme.sidebar))
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 176, height: 150),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.frame = CGRect(x: 0, y: 0, width: 176, height: 150)
    window.isReleasedWhenClosed = false
    defer { window.close() }

    func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
    }
    func snapshot(named name: String) -> NSBitmapImageRep? {
        settle()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let data = bitmap.representation(using: .png, properties: [:]) {
            try? FileManager.default.createDirectory(at: URL(fileURLWithPath: ".build/review"), withIntermediateDirectories: true)
            try? data.write(to: URL(fileURLWithPath: ".build/review/\(name).png"))
        }
        return bitmap
    }

    guard let initial = snapshot(named: "brand-light"), let initialIcon = brandColorBounds(in: initial, matching: brandRed) else {
        check(false, "the selected icon is rendered in the real AppKit-hosted sidebar")
        return
    }
    let titleObservations = brandTextObservations(in: initial)
    let renderedName = titleObservations.map(\.text).joined(separator: " ")
    check(renderedName.replacingOccurrences(of: " ", with: "") == "MatchSticksDriverStation",
          "the sidebar renders the full product name instead of an abbreviation (actual: \(renderedName))")
    check(dockImage === model.appIconCenter.artwork && model.appIconCenter.artwork === light,
          "the brand and Dock share the exact selected artwork instance")
    guard let title = titleObservations.first(where: { $0.text.contains("MatchSticks") }) else {
        check(false, "the full product title can be located below the selected icon")
        return
    }
    check(initialIcon.bottom < title.top,
          "the selected application icon is above the full product name in the rendered layout")

    model.appearanceMode = .dark
    guard let interfaceDark = snapshot(named: "brand-interface-dark"),
          brandColorBounds(in: interfaceDark, matching: brandRed) != nil else {
        check(false, "changing the interface theme does not replace the selected light icon artwork")
        return
    }

    model.iconStyle = .monochrome
    guard let updated = snapshot(named: "brand-monochrome"), let updatedIcon = brandColorBounds(in: updated, matching: brandBlue) else {
        check(false, "changing icon style immediately renders the newly resolved artwork")
        return
    }
    check(model.appIconCenter.artwork === dark && updatedIcon.top == initialIcon.top && updatedIcon.bottom == initialIcon.bottom,
          "the icon style change replaces the pixels without moving the brand layout")
    check(model.appearanceMode == .dark && model.iconAppearance == .light,
          "the interface theme and icon appearance stay independent")

    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let rootSource = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift"), encoding: .utf8)) ?? ""
    check(rootSource.contains("DriverStationBrandView(model: model, isMultiplayerMode: room.isInRoom)") &&
          !rootSource.contains("tr(\"机器人驾驶台\")"),
          "the actual sidebar embeds the branded view bound to multiplayer room state and no longer translates the old subtitle")

    let suiteName = TestSettingsSuite.register("org.ghfrc.driverstation.test.brand.startup")
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.set("monochrome", forKey: "matchsticks.appIconStyle")
    defaults.set("dark", forKey: "matchsticks.appIconAppearance")
    defer { TestSettingsSuite.delete(suiteName) }
    var restoredDockImage: NSImage?
    let restored = DSModel(settingsDefaults: defaults, persistenceEnabled: true) { center in
        center.artworkLoader = { $0 == "app-icon-mono-night" ? dark : light }
        center.systemDarkProvider = { false }
        center.applier = { restoredDockImage = $0 }
    }
    check(restored.iconStyle == .monochrome && restored.iconAppearance == .dark &&
          restored.appIconCenter.style == .monochrome && restored.appIconCenter.mode == .dark,
          "the first brand render restores icon preferences without waiting for start or an explicit settings reload")
    check(restored.appIconCenter.pushedFileNames == ["app-icon-mono-night"] &&
          restored.appIconCenter.artwork === dark && restoredDockImage === dark,
          "the first brand render pushes monochrome dark artwork exactly once and applies the same NSImage")

    check(rootSource.contains("navGroup(tr(\"操作\"), pages: [.operation, .setup, .usb])") &&
          rootSource.contains("navGroup(tr(\"监测\"), pages: [.mac, .robot, .camera, .messages])") &&
          rootSource.contains("navGroup(tr(\"扩展\"), pages: [.room, .ai])"),
          "the sidebar separates Multiplayer Practice and AI Control into an independent Extensions group")
    let operationSource = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/Views/OperationView.swift"), encoding: .utf8)) ?? ""
    if let practiceRange = operationSource.range(of: "DSPanel(title: tr(\"练习赛\"), fillHeight: true)"),
       let maintenanceRange = operationSource.range(of: "maintenancePanel", range: practiceRange.upperBound..<operationSource.endIndex),
       let timelineRange = operationSource.range(of: "matchTimelinePanel", range: maintenanceRange.upperBound..<operationSource.endIndex) {
        check(practiceRange.upperBound < maintenanceRange.lowerBound && maintenanceRange.upperBound < timelineRange.lowerBound,
              "OperationView places Robot Maintenance in the right column below Practice Match and above Match Timeline")
    } else {
        check(false, "OperationView places Robot Maintenance in the right column below Practice Match and above Match Timeline")
    }
    sidebarLayoutAndClippingTests(check)
    desktopLayoutGeometryTests(check)
    multiplayerSidebarBrandIconTests(check)
}

// MARK: - #361 侧栏布局、真实 2x 像素裁切与动态缩放回归

private final class SidebarGeometryBox {
    var latest = RootSidebarGeometry()
}

private struct SidebarObservedRootView: View {
    let model: DSModel
    let updates: UpdateCenter
    let windowFlow: DriverStationWindowFlow
    let initialPage: RootView.Page
    let scheme: ColorScheme
    let box: SidebarGeometryBox

    var body: some View {
        RootView(model: model, updates: updates, windowFlow: windowFlow, initialPage: initialPage)
            .environment(\.colorScheme, scheme)
            .onPreferenceChange(RootSidebarGeometryKey.self) { geometry in
                box.latest = geometry
            }
    }
}

private final class SidebarApprovalProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    var isFinished: Bool { lock.withLock { finished } }

    init(ipc: AIIPCClient) {
        DispatchQueue.global().async {
            _ = try? ipc.call("enable", params: ["duration": 5])
            self.lock.withLock { self.finished = true }
        }
    }
}

@MainActor
private func sidebarLayoutAndClippingTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let previousMode = LanguageManager.shared.mode
    let previousSkipChrome = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"]
    let previousAppearance = NSApplication.shared.appearance
    setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", "1", 1)
    defer {
        LanguageManager.shared.setMode(previousMode)
        NSApplication.shared.appearance = previousAppearance
        if let previousSkipChrome {
            setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", previousSkipChrome, 1)
        } else {
            unsetenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY")
        }
    }

    LanguageManager.shared.setMode(.english)
    let englishTableLoaded = tr("仅供练习与调试") == "Practice & debugging only"
        && tr("AI 控制与权限") == "AI Control & Permissions"
        && tr("联机练习赛") == "Multiplayer Practice"
        && tr("权限与帮助") == "Permissions & Help"
    check(ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"] == nil || englishTableLoaded,
          "#361: 指定 DSCORE_RESOURCE_BUNDLE 时必须加载到真实英文侧栏译文")

    // 默认 scripts/test-ui.sh 全量进程未加载英文资源包；自动用同路径英文包起一次隔离自检子进程，
    // 确保每次 test-ui.sh / validate-all.sh 都实际执行真实英文 1040×740 裁切回归。
    if !englishTableLoaded && ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SIDEBAR_EN_CHILD"] != "1" {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        let bundle = executable.deletingLastPathComponent()
            .appendingPathComponent("uitest/DSCoreResources/MatchSticksDriverStaion_DSCore.bundle")
        let stringsPath = bundle.appendingPathComponent("Contents/Resources/en.lproj/Localizable.strings").path
        if FileManager.default.fileExists(atPath: stringsPath) {
            let childSupport = URL(fileURLWithPath: "/tmp", isDirectory: true)
                .appendingPathComponent("msds-sb-en-\(UUID().uuidString.prefix(8))", isDirectory: true)
            let childSuite = TestSettingsSuite.register("org.ghfrc.driverstation.test.sidebar.enchild")
            try? FileManager.default.createDirectory(at: childSupport, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: childSupport)
                TestSettingsSuite.delete(childSuite)
            }
            let process = Process()
            process.executableURL = executable
            process.arguments = ["--brand-only"]
            var env = ProcessInfo.processInfo.environment
            env["DSCORE_RESOURCE_BUNDLE"] = bundle.path
            env["MATCHSTICKS_DS_SIDEBAR_EN_CHILD"] = "1"
            env["MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO"] = "1"
            env["MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN"] = "builtin"
            env[AppSupportDirectory.overrideEnvironmentKey] = childSupport.path
            env["MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE"] = childSuite
            env["MATCHSTICKS_DRIVER_STATION_SETTINGS_SUITE"] = childSuite
            env["MATCHSTICKS_DS_SETTINGS_SUITE"] = childSuite
            env["GHDS_SETTINGS_SUITE"] = childSuite
            process.environment = env
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                process.waitUntilExit()
                let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                check(process.terminationStatus == 0 && output.contains("0 failures"),
                      "#361: 真实英文资源子进程回归全部通过（exit=\(process.terminationStatus)）\(process.terminationStatus == 0 ? "" : "\n\(output)")")
            } catch {
                check(false, "#361: 无法启动真实英文资源子进程回归：\(error)")
            }
        }
    }

    let snapshotDir: URL? = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SIDEBAR_SNAPSHOT_DIR"].flatMap { raw in
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = URL(fileURLWithPath: trimmed, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    let tempDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("msds-sb-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let iconsDir = Bundle.module.bundleURL.appendingPathComponent("Contents/Resources/AppIcons")
    func makeModel(subdir: String, team: Int = 0) -> (model: DSModel, suite: TestSettingsSuite.Handle, dir: URL) {
        let dir = tempDir.appendingPathComponent(subdir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let suite = TestSettingsSuite.make("org.ghfrc.driverstation.test.sidebar.\(subdir)")
        let config = AIDesktopConfiguration(
            endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai.sock").path),
            tokenFile: dir.appendingPathComponent("ai.token").path,
            auditDirectory: dir,
            ntPort: 5810
        )
        let model = DSModel(
            settingsDefaults: suite.defaults,
            persistenceEnabled: false,
            globalStopTap: TestStopTap(),
            configureAppIcon: { center in
                center.artworkLoader = { NSImage(contentsOf: iconsDir.appendingPathComponent("\($0).png")) }
                center.applier = { _ in }
            },
            aiConfiguration: config
        )
        model.appIconCenter.reapply()
        model.teamNumber = team
        return (model, suite, dir)
    }

    func settle(_ window: NSWindow, _ hosting: NSView, duration: TimeInterval = 0.06) {
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
    }

    func render2x(_ hosting: NSView, size: CGSize) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: 2, y: 2)
        hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    func saveSnapshot(_ rep: NSBitmapImageRep, name: String) {
        guard let snapshotDir, let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: snapshotDir.appendingPathComponent("\(name)@2x.png"))
    }

    let orderedNavPages: [RootView.Page] = [
        .operation, .setup, .usb,
        .mac, .robot, .camera, .messages,
        .room, .ai,
        .settings, .permissions
    ]

    func verifyLayout(
        label: String,
        geometry: RootSidebarGeometry,
        bitmap: NSBitmapImageRep,
        language: LanguageMode,
        expectAllNavVisible: Bool,
        expectedTeamToken: String,
        runOCR: Bool
    ) {
        guard let sidebarRect = geometry.frames[.sidebarBounds],
              let viewportRect = geometry.frames[.scrollViewport],
              let brandRect = geometry.frames[.brand],
              let teamRect = geometry.frames[.teamStatus],
              let noticeRect = geometry.frames[.practiceNotice] else {
            check(false, "#361(\(label)): 侧栏关键元素几何上报完整")
            return
        }
        check(abs(sidebarRect.width - 196) <= 1 && sidebarRect.height > 0,
              "#361(\(label)): 侧栏宽度保持 196pt（实际 \(sidebarRect)）")
        check(brandRect.minY >= 24 && brandRect.minY <= 34,
              "#361(\(label)): 顶部品牌区未因溢出被上推（brand.minY=\(brandRect.minY)）")

        let noticeBottomClearance = sidebarRect.maxY - noticeRect.maxY
        check(noticeRect.height >= 11 && noticeRect.width >= 60,
              "#361(\(label)): 底部练习说明具备完整尺寸（\(noticeRect)）")
        check(noticeBottomClearance >= 10,
              "#361(\(label)): 底部练习说明完整落在侧栏边界内且保留底部安全距（clearance=\(noticeBottomClearance)pt）")
        check(teamRect.height >= 12 && teamRect.maxY <= noticeRect.minY + 0.5,
              "#361(\(label)): 队伍行位于练习说明上方且不重叠（team=\(teamRect), notice=\(noticeRect)）")
        check(viewportRect.maxY < teamRect.minY,
              "#361(\(label)): 导航滚动区位于底部分隔与说明之上（viewportMaxY=\(viewportRect.maxY), teamMinY=\(teamRect.minY)）")

        var previousMaxY = brandRect.maxY
        for page in orderedNavPages {
            guard let rowRect = geometry.frames[.nav(page)] else {
                check(false, "#361(\(label)): 导航项 \(page.rawValue) 几何缺失")
                continue
            }
            check(rowRect.height >= 28 && rowRect.minY >= previousMaxY - 0.5,
                  "#361(\(label)): 导航项 \(page.rawValue) 顺序排布且无重叠（\(rowRect), prevMaxY=\(previousMaxY)）")
            if expectAllNavVisible {
                check(rowRect.minY >= viewportRect.minY - 0.5 && rowRect.maxY <= viewportRect.maxY + 0.5,
                      "#361(\(label)): 导航项 \(page.rawValue) 完整落在可视区无需滚动（row=\(rowRect), viewport=\(viewportRect)）")
            }
            previousMaxY = rowRect.maxY
        }

        let clearancePx = sidebarBottomClearancePixels(in: bitmap)
        check(clearancePx >= 16,
              "#361(\(label)): 2x 实际像素底部留白充足、无底边文字裁切（bottomClearance=\(clearancePx)px）")
        let topMarginPx = sidebarTopContentStartPixel(in: bitmap)
        check(topMarginPx >= 56,
              "#361(\(label)): 2x 实际像素顶部品牌区留白正常、未被上推（firstContentY=\(topMarginPx)px）")
        check(sidebarFooterHasVisibleInk(in: bitmap, noticeRect: noticeRect),
              "#361(\(label)): 2x 实际像素确认底部练习说明区域真实绘制了前景文字")

        if runOCR {
            let expectedNotice = language == .english ? "Practice & debugging only" : "仅供练习与调试"
            let ocrText = sidebarFooterOCR(in: bitmap, language: language)
            let normalizedOCR = ocrText.lowercased().replacingOccurrences(of: " ", with: "")
            let normalizedNotice = expectedNotice.lowercased().replacingOccurrences(of: " ", with: "")
            let normalizedTeam = expectedTeamToken.lowercased().replacingOccurrences(of: " ", with: "")
            check(normalizedOCR.contains(normalizedTeam) && normalizedOCR.contains(normalizedNotice),
                  "#361(\(label)): 2x 底部截图 OCR 完整可读（期望 '\(expectedTeamToken)' + '\(expectedNotice)'，实际 '\(ocrText)'）")
        }
    }

    func runScenario(
        label: String,
        size: CGSize,
        scheme: ColorScheme,
        language: LanguageMode,
        page: RootView.Page = .ai,
        model: DSModel,
        expectAllNavVisible: Bool = true,
        expectedTeamToken: String,
        runOCR: Bool = false,
        snapshotName: String? = nil
    ) -> (bitmap: NSBitmapImageRep?, geometry: RootSidebarGeometry, scrollView: NSScrollView?) {
        LanguageManager.shared.setMode(language)
        let box = SidebarGeometryBox()
        let root = SidebarObservedRootView(
            model: model,
            updates: UpdateCenter(),
            windowFlow: DriverStationWindowFlow(),
            initialPage: page,
            scheme: scheme,
            box: box
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }
        settle(window, hosting)
        let scrollView = findSidebarScrollView(in: hosting)
        guard let bitmap = render2x(hosting, size: size) else {
            check(false, "#361(\(label)): 2x 离屏渲染初始化")
            return (nil, box.latest, scrollView)
        }
        if let snapshotName { saveSnapshot(bitmap, name: snapshotName) }
        verifyLayout(
            label: label,
            geometry: box.latest,
            bitmap: bitmap,
            language: language,
            expectAllNavVisible: expectAllNavVisible,
            expectedTeamToken: expectedTeamToken,
            runOCR: runOCR
        )
        return (bitmap, box.latest, scrollView)
    }

    // 1. 常规矩阵：1040×740（浅/深、中/英、AI 未启用）、1100×720、1180×820、1440×960
    let languagesToCheck: [LanguageMode] = englishTableLoaded ? [.english, .chinese] : [.chinese]
    let baseFixture = makeModel(subdir: "base", team: 0)
    defer { baseFixture.suite.delete() }

    var enMinLightBitmap: NSBitmapImageRep?
    for lang in languagesToCheck {
        let tag = lang == .english ? "en" : "zh"
        let teamToken = lang == .english ? "No team set" : "尚未设置队伍"

        let minLight = runScenario(
            label: "1040x740-\(tag)-light-off",
            size: CGSize(width: 1040, height: 740),
            scheme: .light,
            language: lang,
            page: .ai,
            model: baseFixture.model,
            expectedTeamToken: teamToken,
            runOCR: true,
            snapshotName: "sidebar-1040x740-\(tag)-light-off"
        )
        if lang == .english { enMinLightBitmap = minLight.bitmap }

        _ = runScenario(
            label: "1040x740-\(tag)-dark-off",
            size: CGSize(width: 1040, height: 740),
            scheme: .dark,
            language: lang,
            page: .ai,
            model: baseFixture.model,
            expectedTeamToken: teamToken,
            runOCR: true,
            snapshotName: "sidebar-1040x740-\(tag)-dark-off"
        )

        _ = runScenario(
            label: "1100x720-\(tag)-light-off",
            size: CGSize(width: 1100, height: 720),
            scheme: .light,
            language: lang,
            page: .operation,
            model: baseFixture.model,
            expectedTeamToken: teamToken
        )

        _ = runScenario(
            label: "1180x820-\(tag)-light-off",
            size: CGSize(width: 1180, height: 820),
            scheme: .light,
            language: lang,
            page: .operation,
            model: baseFixture.model,
            expectedTeamToken: teamToken,
            snapshotName: lang == .english ? "sidebar-1180x820-en-light" : nil
        )

        _ = runScenario(
            label: "1440x960-\(tag)-dark-off",
            size: CGSize(width: 1440, height: 960),
            scheme: .dark,
            language: lang,
            page: .ai,
            model: baseFixture.model,
            expectedTeamToken: teamToken,
            snapshotName: lang == .english ? "sidebar-1440x960-en-dark" : nil
        )
    }

    // 2. 负对照（裁切检测器自检）：人为裁掉底部留白和半截练习说明，验证检测器必报失败
    if let goodBitmap = enMinLightBitmap {
        let clipped = makeSyntheticallyClippedBottomBitmap(from: goodBitmap, dropBottomPixels: 46)
        check(clipped != nil, "#361(negative): 构造底部裁切负对照位图")
        if let clipped {
            let clippedClearance = sidebarBottomClearancePixels(in: clipped)
            let clippedOCR = sidebarFooterOCR(in: clipped, language: .english)
                .lowercased().replacingOccurrences(of: " ", with: "")
            check(clippedClearance < 8,
                  "#361(negative): 裁切检测器能捕获底边文字被截断（clippedClearance=\(clippedClearance)px）")
            check(!clippedOCR.contains("practice&debuggingonly"),
                  "#361(negative): OCR 能区分完整说明与被裁切残缺文字（实际 '\(clippedOCR)'）")
        }
    }

    // 3. AI 活动态（带状态点 + 队伍号）与真实 AI 待审批态（带数字角标）
    let primaryLang: LanguageMode = englishTableLoaded ? .english : .chinese
    let primaryTag = primaryLang == .english ? "en" : "zh"

    let activeFixture = makeModel(subdir: "active", team: 2590)
    defer {
        _ = activeFixture.model.cutOffAI()
        activeFixture.suite.delete()
    }
    activeFixture.model.aiLifecycleMonitorOverrideForTest = true
    activeFixture.model.manualIP = "127.0.0.1"
    activeFixture.model.commState = .connected(host: "127.0.0.1")
    activeFixture.model.robotTrace.hasRobotCode = true
    check(activeFixture.model.applyAIPolicy(.preset(.simOnly)), "#361(active): 启用 Sim-Only 策略显示 AI 活动指示")
    _ = runScenario(
        label: "1040x740-\(primaryTag)-light-ai-active",
        size: CGSize(width: 1040, height: 740),
        scheme: .light,
        language: primaryLang,
        page: .ai,
        model: activeFixture.model,
        expectedTeamToken: "TEAM 2590",
        runOCR: true,
        snapshotName: "sidebar-1040x740-\(primaryTag)-light-ai-active"
    )

    let approvalFixture = makeModel(subdir: "approval", team: 0)
    defer { approvalFixture.suite.delete() }
    approvalFixture.model.aiLifecycleMonitorOverrideForTest = true
    approvalFixture.model.manualIP = "127.0.0.1"
    approvalFixture.model.commState = .connected(host: "127.0.0.1")
    approvalFixture.model.robotTrace.hasRobotCode = true
    let approvalSock = approvalFixture.dir.appendingPathComponent("ai.sock").path
    var ipcOptions = AIIPCClient.Options()
    ipcOptions.tokenFilePath = approvalFixture.dir.appendingPathComponent("ai.token").path
    let approvalIPC = AIIPCClient(endpoint: AILocalEndpoint(address: approvalSock), options: ipcOptions)
    let approvalApplied = approvalFixture.model.applyAIPolicy(.preset(.askBeforeAct))
        && approvalFixture.model.startAIListening()
    check(approvalApplied, "#361(approval): 启用 Ask-Before-Act 与本机 IPC 监听")
    if approvalApplied {
        defer {
            _ = approvalFixture.model.cutOffAI()
            approvalIPC.close()
            let cleanupDeadline = Date().addingTimeInterval(2.0)
            while Date() < cleanupDeadline {
                approvalFixture.model.refreshAIState()
                if !approvalFixture.model.aiState.listening && !FileManager.default.fileExists(atPath: approvalSock) {
                    break
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        do {
            try approvalIPC.connect()
            let pendingProbe = SidebarApprovalProbe(ipc: approvalIPC)
            let waitDeadline = Date().addingTimeInterval(3.0)
            while Date() < waitDeadline {
                approvalFixture.model.beatHeartbeatForAITest()
                approvalFixture.model.refreshAIState()
                if approvalFixture.model.aiBadge.pendingCount == 1 { break }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            check(approvalFixture.model.aiBadge.pendingCount == 1,
                  "#361(approval): 侧栏 AI 审批角标真实进入待审批态（pending=\(approvalFixture.model.aiBadge.pendingCount)）")
            _ = runScenario(
                label: "1040x740-\(primaryTag)-dark-ai-approval",
                size: CGSize(width: 1040, height: 740),
                scheme: .dark,
                language: primaryLang,
                page: .ai,
                model: approvalFixture.model,
                expectedTeamToken: primaryLang == .english ? "No team set" : "尚未设置队伍",
                runOCR: true,
                snapshotName: "sidebar-1040x740-\(primaryTag)-dark-ai-approval"
            )
            if let id = approvalFixture.model.aiState.pendingApprovals.first?.id {
                _ = approvalFixture.model.decideAIApproval(id: id, approve: false)
            }
            let doneDeadline = Date().addingTimeInterval(2.0)
            while Date() < doneDeadline && !pendingProbe.isFinished {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        } catch {
            check(false, "#361(approval): 本机 IPC 连接异常 \(error)")
        }
    }

    // 4. 连续动态缩放：从 1440×960 连续缩小到 1040×740 再回到 1280×860
    do {
        LanguageManager.shared.setMode(primaryLang)
        let box = SidebarGeometryBox()
        let root = SidebarObservedRootView(
            model: baseFixture.model,
            updates: UpdateCenter(),
            windowFlow: DriverStationWindowFlow(),
            initialPage: .ai,
            scheme: .light,
            box: box
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        let initialSize = CGSize(width: 1440, height: 960)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: initialSize),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }
        let steps: [CGSize] = [
            CGSize(width: 1440, height: 960),
            CGSize(width: 1320, height: 880),
            CGSize(width: 1180, height: 820),
            CGSize(width: 1100, height: 780),
            CGSize(width: 1040, height: 740),
            CGSize(width: 1280, height: 860),
        ]
        var initialBrandTop: CGFloat?
        for step in steps {
            window.setContentSize(step)
            hosting.frame = NSRect(origin: .zero, size: step)
            settle(window, hosting)
            guard let bitmap = render2x(hosting, size: step) else {
                check(false, "#361(resize \(Int(step.width))x\(Int(step.height))): 渲染失败")
                continue
            }
            if step == CGSize(width: 1040, height: 740) {
                saveSnapshot(bitmap, name: "sidebar-resize-end-1040x740-\(primaryTag)-light")
            }
            verifyLayout(
                label: "resize-\(Int(step.width))x\(Int(step.height))-\(primaryTag)",
                geometry: box.latest,
                bitmap: bitmap,
                language: primaryLang,
                expectAllNavVisible: true,
                expectedTeamToken: primaryLang == .english ? "No team set" : "尚未设置队伍",
                runOCR: step == CGSize(width: 1040, height: 740)
            )
            if let brandMinY = box.latest.frames[.brand]?.minY {
                if let expected = initialBrandTop {
                    check(abs(brandMinY - expected) <= 1.0,
                          "#361(resize \(Int(step.width))x\(Int(step.height))): 缩放期间品牌顶距稳定（\(brandMinY) vs \(expected)）")
                } else {
                    initialBrandTop = brandMinY
                }
            }
        }
    }

    // 5. 隐藏标题栏（fullSizeContentView）安全区验证：确认品牌区在红绿灯下方、底部说明不裁切
    do {
        LanguageManager.shared.setMode(primaryLang)
        let box = SidebarGeometryBox()
        let root = SidebarObservedRootView(
            model: baseFixture.model,
            updates: UpdateCenter(),
            windowFlow: DriverStationWindowFlow(),
            initialPage: .ai,
            scheme: .light,
            box: box
        )
        let hosting = NSHostingView(rootView: root)
        let size = CGSize(width: 1040, height: 740)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }
        settle(window, hosting)
        let safeTop = window.frame.height - window.contentLayoutRect.height
        let closeBottomFromTop: CGFloat = {
            guard let close = window.standardWindowButton(.closeButton), let superv = close.superview else { return 24 }
            let inWin = superv.convert(close.frame, to: nil)
            return window.frame.height - inWin.minY
        }()
        if let brandRect = box.latest.frames[.brand],
           let sidebarRect = box.latest.frames[.sidebarBounds],
           let noticeRect = box.latest.frames[.practiceNotice] {
            let brandTopFromWindowTop = safeTop + brandRect.minY
            check(brandTopFromWindowTop >= closeBottomFromTop + 20,
                  "#361(hiddenTitleBar): 品牌区完整位于红绿灯下方（brandTop=\(brandTopFromWindowTop), trafficLightBottom=\(closeBottomFromTop)）")
            check(sidebarRect.maxY - noticeRect.maxY >= 10,
                  "#361(hiddenTitleBar): 隐藏标题栏 1040×740 窗口底部练习说明完整可见（clearance=\(sidebarRect.maxY - noticeRect.maxY)pt）")
        } else {
            check(false, "#361(hiddenTitleBar): 获取隐藏标题栏窗口侧栏几何")
        }
    }

    // 6. 极小高度压力回退（1040×640，低于产品最小高 740）：底部安全说明固定不裁切，导航区自动启用滚动
    do {
        let stress = runScenario(
            label: "stress-1040x640-\(primaryTag)-light",
            size: CGSize(width: 1040, height: 640),
            scheme: .light,
            language: primaryLang,
            page: .ai,
            model: baseFixture.model,
            expectAllNavVisible: false,
            expectedTeamToken: primaryLang == .english ? "No team set" : "尚未设置队伍",
            runOCR: true,
            snapshotName: "sidebar-stress-1040x640-\(primaryTag)-light"
        )
        if let scrollView = stress.scrollView, let docView = scrollView.documentView {
            check(docView.frame.height > scrollView.contentSize.height + 1,
                  "#361(stress-640): 极端矮窗口下侧栏导航启用滚动避免裁切（docH=\(docView.frame.height), viewportH=\(scrollView.contentSize.height)）")
        } else {
            check(false, "#361(stress-640): 侧栏应包含导航滚动容器")
        }
    }
}

private func findSidebarScrollView(in view: NSView) -> NSScrollView? {
    if let scroll = view as? NSScrollView, scroll.frame.width <= 220 { return scroll }
    for child in view.subviews {
        if let found = findSidebarScrollView(in: child) { return found }
    }
    return nil
}

private func findMainContentScrollView(in view: NSView) -> NSScrollView? {
    if let scroll = view as? NSScrollView, scroll.frame.width > 220 { return scroll }
    for child in view.subviews {
        if let found = findMainContentScrollView(in: child) { return found }
    }
    return nil
}

/// 返回 AppKit `.legacy` 纵向滚动条在滚动视图内侧实际占用的布局宽度（`0` 表示叠加滚动条或未占位）。
/// 外接/蓝牙鼠标下 macOS 默认 `AppleShowScrollBars=Automatic` 或显式 `Always` 会启用 `.legacy` 滚动条，
/// 使 `ScrollView` 内容区比外层 `DSStatusBar` 窄一个真实滚动条轨道宽度（约 15–17pt）；只读实际内容区缩进，
/// 不放宽布局对齐容差（#714）。
private func legacyVerticalScrollerInset(of scrollView: NSScrollView?) -> CGFloat {
    guard let scrollView, scrollView.scrollerStyle == .legacy else { return 0 }
    let clipInset = max(0, scrollView.bounds.width - scrollView.contentView.frame.width)
    if clipInset > 0 { return clipInset }
    guard scrollView.hasVerticalScroller,
          let scroller = scrollView.verticalScroller,
          !scroller.isHidden else { return 0 }
    return max(0, scroller.frame.width)
}

private func sidebarPixelDiff(_ a: NSColor, _ b: NSColor) -> CGFloat {
    abs(a.redComponent - b.redComponent)
        + abs(a.greenComponent - b.greenComponent)
        + abs(a.blueComponent - b.blueComponent)
}

/// 扫描 2x 侧栏（x: 20..<372 px）自底向上的纯背景行数，0 表示文字紧贴底边或已裁切。
private func sidebarBottomClearancePixels(in bitmap: NSBitmapImageRep) -> Int {
    guard let bg = bitmap.colorAt(x: 10, y: 10) else { return 0 }
    let maxX = min(372, bitmap.pixelsWide - 1)
    for offset in 0..<bitmap.pixelsHigh {
        let y = bitmap.pixelsHigh - 1 - offset
        for x in stride(from: 20, to: maxX, by: 2) {
            if let c = bitmap.colorAt(x: x, y: y), sidebarPixelDiff(c, bg) > 0.05 {
                return offset
            }
        }
    }
    return bitmap.pixelsHigh
}

/// 扫描 2x 侧栏自顶向下的首个非背景像素行（用于检测溢出居中导致品牌图标被上推）。
private func sidebarTopContentStartPixel(in bitmap: NSBitmapImageRep) -> Int {
    guard let bg = bitmap.colorAt(x: 10, y: 10) else { return 0 }
    let maxX = min(372, bitmap.pixelsWide - 1)
    for y in 0..<bitmap.pixelsHigh {
        for x in stride(from: 20, to: maxX, by: 2) {
            if let c = bitmap.colorAt(x: x, y: y), sidebarPixelDiff(c, bg) > 0.05 {
                return y
            }
        }
    }
    return bitmap.pixelsHigh
}

private func sidebarFooterHasVisibleInk(in bitmap: NSBitmapImageRep, noticeRect: CGRect) -> Bool {
    guard let bg = bitmap.colorAt(x: 10, y: 10) else { return false }
    let minX = max(0, Int(noticeRect.minX * 2))
    let maxX = min(bitmap.pixelsWide - 1, Int(noticeRect.maxX * 2))
    let minY = max(0, Int(noticeRect.minY * 2))
    let maxY = min(bitmap.pixelsHigh - 1, Int(noticeRect.maxY * 2))
    guard minX < maxX, minY < maxY else { return false }
    var inkCount = 0
    for y in minY...maxY {
        for x in minX...maxX {
            if let c = bitmap.colorAt(x: x, y: y), sidebarPixelDiff(c, bg) > 0.08 {
                inkCount += 1
                if inkCount >= 20 { return true }
            }
        }
    }
    return false
}

/// 构造模拟 #361 裁切的负对照位图：将侧栏内容下移 dropBottomPixels，使底边练习说明只露字顶。
private func makeSyntheticallyClippedBottomBitmap(from bitmap: NSBitmapImageRep, dropBottomPixels: Int) -> NSBitmapImageRep? {
    guard let cgImage = bitmap.cgImage,
          dropBottomPixels > 0,
          dropBottomPixels < bitmap.pixelsHigh,
          let rep = NSBitmapImageRep(
              bitmapDataPlanes: nil,
              pixelsWide: bitmap.pixelsWide,
              pixelsHigh: bitmap.pixelsHigh,
              bitsPerSample: 8,
              samplesPerPixel: 4,
              hasAlpha: true,
              isPlanar: false,
              colorSpaceName: .deviceRGB,
              bytesPerRow: 0,
              bitsPerPixel: 0
          ),
          let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.cgContext.draw(cgImage, in: CGRect(x: 0, y: -CGFloat(dropBottomPixels),
                                           width: CGFloat(bitmap.pixelsWide), height: CGFloat(bitmap.pixelsHigh)))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

private func sidebarFooterOCR(in bitmap: NSBitmapImageRep, language: LanguageMode) -> String {
    guard let cgImage = bitmap.cgImage else { return "" }
    let cropWidth = min(392, cgImage.width)
    let cropHeight = min(130, cgImage.height)
    let cropRect = CGRect(x: 0, y: cgImage.height - cropHeight, width: cropWidth, height: cropHeight)
    guard let cropped = cgImage.cropping(to: cropRect),
          let context = CGContext(
              data: nil,
              width: cropped.width * 2,
              height: cropped.height * 2,
              bitsPerComponent: 8,
              bytesPerRow: cropped.width * 8,
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return "" }
    context.interpolationQuality = .high
    context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width * 2, height: cropped.height * 2))
    guard let scaled = context.makeImage() else { return "" }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.recognitionLanguages = language == .english ? ["en-US"] : ["zh-Hans", "en-US"]
    guard let _ = try? VNImageRequestHandler(cgImage: scaled, options: [:]).perform([request]),
          let observations = request.results else { return "" }
    return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
}

/// Boundary pixels for the brand detector, independent of the attached display. The AppKit snapshot
/// lives in the display's color space, not sRGB: there sRGB red is no longer (255, 0, 0) and its green
/// channel lands exactly on 51/255 = 0.2000, the value the former `green < 0.2` threshold rejected.
/// Display P3 reproduces that boundary without a wide-gamut display.
@MainActor
private func checkSyntheticBrandPixels(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
                                       brandRed: NSColor, brandBlue: NSColor) {
    let space = NSColorSpace.displayP3
    func bitmap(_ codes: [CGFloat]) -> NSBitmapImageRep? {
        guard codes.count == 3, let cgSpace = space.cgColorSpace,
              let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                      space: cgSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(NSColor(colorSpace: space, components: codes + [1], count: 4).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image)
    }
    func detected(_ codes: [CGFloat]) -> Bool {
        bitmap(codes).flatMap { brandColorBounds(in: $0, matching: brandRed) } != nil
    }
    func shifted(_ codes: [CGFloat], by steps: CGFloat) -> [CGFloat] {
        codes.map { $0 + steps / 255 }
    }

    let sidebar = NSColor(srgbRed: 0xF1 / 255, green: 0xF1 / 255, blue: 0xF3 / 255, alpha: 1)
    guard let red = brandPixelChannels(of: brandRed, in: space),
          let background = brandPixelChannels(of: sidebar, in: space),
          let blue = brandPixelChannels(of: brandBlue, in: space),
          let otherRed = brandPixelChannels(of: NSColor.systemRed, in: space) else {
        check(false, "every synthetic color can be resolved in Display P3")
        return
    }
    check((red[1] * 255).rounded() == 51,
          "precondition: the declared brand red quantizes to green exactly 51/255 in Display P3 (actual: \(red[1] * 255))")
    check(detected(red), "a brand pixel whose green quantizes to exactly 0.2000 is detected")
    check(detected(shifted(red, by: 1)), "a brand pixel one 8-bit code step above the declared color is detected")
    check(detected(shifted(red, by: -1)), "a brand pixel one 8-bit code step below the declared color is detected")
    check(!detected(shifted(red, by: 2)), "a brand pixel two 8-bit code steps away is a different color")
    check(!detected(background), "a snapshot holding only the sidebar background carries no icon")
    check(!detected(blue), "the other artwork's color is not mistaken for the selected one")
    check(!detected(otherRed), "a different red is not accepted as the declared color")
}

/// Vertical extent of the opaque pixels that render `declared`, resolved in the snapshot's own color space.
private func brandColorBounds(in bitmap: NSBitmapImageRep, matching declared: NSColor) -> (top: Int, bottom: Int)? {
    guard bitmap.colorSpace.colorSpaceModel == .rgb,
          let expected = brandPixelChannels(of: declared, in: bitmap.colorSpace) else { return nil }
    var top = Int.max
    var bottom = Int.min
    for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide {
            guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.9 else { continue }
            // colorAt hands back the bitmap's raw components (merely tagged Generic RGB), so they
            // already live in bitmap.colorSpace and must not be converted again.
            let channels = [color.redComponent, color.greenComponent, color.blueComponent]
            guard zip(channels, expected).allSatisfy({ abs($0 - $1) <= brandPixelTolerance }) else { continue }
            top = min(top, y)
            bottom = max(bottom, y)
        }
    }
    return top == Int.max ? nil : (top, bottom)
}

/// One 8-bit code step per side around the renderer's quantization, plus an epsilon for floating-point noise on the boundary.
private let brandPixelTolerance: CGFloat = 1 / 255 + 1e-6

/// `color` in `space` rounded to the 8-bit channels the snapshot renderer produces, as 0...1 fractions.
private func brandPixelChannels(of color: NSColor, in space: NSColorSpace) -> [CGFloat]? {
    color.usingColorSpace(space).map { converted in
        [converted.redComponent, converted.greenComponent, converted.blueComponent].map { ($0 * 255).rounded() / 255 }
    }
}

private func brandTextObservations(in bitmap: NSBitmapImageRep) -> [(text: String, top: Int)] {
    guard let image = bitmap.cgImage,
          let context = CGContext(data: nil, width: image.width * 2, height: image.height * 2,
                                  bitsPerComponent: 8, bytesPerRow: image.width * 8,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width * 2, height: image.height * 2))
    guard let scaledImage = context.makeImage() else { return [] }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.recognitionLanguages = ["en-US"]
    guard let _ = try? VNImageRequestHandler(cgImage: scaledImage, options: [:]).perform([request]),
          let observations = request.results else { return [] }
    return observations.compactMap { observation in
        guard let candidate = observation.topCandidates(1).first else { return nil }
        return (candidate.string, Int((1 - observation.boundingBox.maxY) * CGFloat(bitmap.pixelsHigh)))
    }.sorted { $0.top < $1.top }
}

// MARK: - §0.1 桌面布局几何与 2x 截图回归（侧栏三分组、右上角留白、驾驶页维护区右移与底边齐平）

private final class DesktopLayoutObserverBox {
    var sidebar = RootSidebarGeometry()
    var layout = DesktopLayoutGeometry()
}

private struct DesktopLayoutObservedRootView: View {
    let model: DSModel
    let updates: UpdateCenter
    let windowFlow: DriverStationWindowFlow
    let initialPage: RootView.Page
    let acceptance: AcceptanceInstanceContext?
    let scheme: ColorScheme
    let box: DesktopLayoutObserverBox

    var body: some View {
        RootView(
            model: model,
            updates: updates,
            windowFlow: windowFlow,
            initialPage: initialPage,
            acceptance: acceptance
        )
        .environment(\.colorScheme, scheme)
        .onPreferenceChange(RootSidebarGeometryKey.self) { geometry in
            box.sidebar = geometry
        }
        .onPreferenceChange(DesktopLayoutGeometryKey.self) { geometry in
            box.layout = geometry
        }
    }
}

@MainActor
func desktopLayoutGeometryTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let previousMode = LanguageManager.shared.mode
    let previousSkipChrome = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"]
    let previousAppearance = NSApplication.shared.appearance
    // 本测试验证真实主窗口右上角 WindowChromeControls 的留白与对齐，必须显式启用它。
    unsetenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY")
    defer {
        LanguageManager.shared.setMode(previousMode)
        NSApplication.shared.appearance = previousAppearance
        if let previousSkipChrome {
            setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", previousSkipChrome, 1)
        } else {
            unsetenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY")
        }
    }

    LanguageManager.shared.setMode(.english)
    let englishTableLoaded = tr("扩展") == "Extensions"
        && tr("机器人维护") == "Robot Maintenance"
        && tr("迷你驾驶台") == "Mini Driver Station"
    check(ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"] == nil || englishTableLoaded,
          "§0.1: 指定 DSCORE_RESOURCE_BUNDLE 时必须加载真实英文表（扩展/机器人维护/迷你驾驶台）")

    let snapshotDir: URL? = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_LAYOUT_SNAPSHOT_DIR"].flatMap { raw in
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = URL(fileURLWithPath: trimmed, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    let iconsDir = Bundle.module.bundleURL.appendingPathComponent("Contents/Resources/AppIcons")
    func makeModel(team: Int = 1234, connected: Bool = true, enabled: Bool = false, estop: Bool = false) -> (DSModel, TestSettingsSuite.Handle) {
        let suite = TestSettingsSuite.make("org.ghfrc.driverstation.test.layout")
        let model = DSModel(
            settingsDefaults: suite.defaults,
            persistenceEnabled: false,
            globalStopTap: TestStopTap(),
            configureAppIcon: { center in
                center.artworkLoader = { NSImage(contentsOf: iconsDir.appendingPathComponent("\($0).png")) }
                center.applier = { _ in }
            }
        )
        model.appIconCenter.reapply()
        model.teamNumber = team
        if connected {
            model.commState = .connected(host: "10.12.34.2")
            model.robotTrace.hasRobotCode = true
            model.batteryVolts = 12.42
        }
        if enabled {
            model.setEnabled(true)
        }
        if estop {
            model.triggerEstop()
        }
        return (model, suite)
    }

    enum UpdateBadgeFixture {
        case none
        case downloading(Int)
        case ready
    }

    func renderCase(
        label: String,
        size: CGSize,
        scheme: ColorScheme,
        language: LanguageMode,
        page: RootView.Page,
        model: DSModel,
        badge: UpdateBadgeFixture = .none,
        acceptance: AcceptanceInstanceContext? = nil,
        verifyOperationColumns: Bool = false
    ) {
        LanguageManager.shared.setMode(language)
        let updates = UpdateCenter()
        switch badge {
        case .none:
            break
        case .downloading(let pct):
            updates.flow.downloadStarted(version: "0.2.99-beta")
            updates.flow.downloadProgress(Double(pct) / 100.0)
        case .ready:
            updates.flow.gateStateProvider = { UpdateSafetyGate.State(enabled: false, commConnected: false, estopEngaged: false) }
            updates.flow.downloadStarted(version: "0.2.99-beta")
            updates.flow.downloadCompleted(version: "0.2.99-beta")
        }

        let box = DesktopLayoutObserverBox()
        let root = DesktopLayoutObservedRootView(
            model: model,
            updates: updates,
            windowFlow: DriverStationWindowFlow(),
            initialPage: page,
            acceptance: acceptance,
            scheme: scheme,
            box: box
        )
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        let window = OffscreenBitmapWindow(
            size: size,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            appearance: scheme == .dark ? .darkAqua : .aqua,
            scale: 2
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        check(!window.isVisible, "§0.1(\(label)): 布局回归窗口保持离屏不显示")

        if let snapshotDir,
           let rep = NSBitmapImageRep(
               bitmapDataPlanes: nil,
               pixelsWide: Int(size.width * 2),
               pixelsHigh: Int(size.height * 2),
               bitsPerSample: 8,
               samplesPerPixel: 4,
               hasAlpha: true,
               isPlanar: false,
               colorSpaceName: .deviceRGB,
               bytesPerRow: 0,
               bitsPerPixel: 0
           ),
           let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.scaleBy(x: 2, y: 2)
            hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
            NSGraphicsContext.restoreGraphicsState()
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: snapshotDir.appendingPathComponent("swiftui-\(label)@2x.png"))
            }
        }

        let sb = box.sidebar.frames
        let ly = box.layout.frames

        // 1. 侧栏三分组顺序与成员归属
        let opTitle = tr("操作")
        let monTitle = tr("监测")
        let extTitle = tr("扩展")
        if let gOp = sb[.groupTitle(opTitle)],
           let gMon = sb[.groupTitle(monTitle)],
           let gExt = sb[.groupTitle(extTitle)],
           let rOp = sb[.nav(.operation)],
           let rSetup = sb[.nav(.setup)],
           let rUsb = sb[.nav(.usb)],
           let rMac = sb[.nav(.mac)],
           let rRoom = sb[.nav(.room)],
           let rAI = sb[.nav(.ai)],
           let rSettings = sb[.nav(.settings)] {
            check(gOp.maxY <= rOp.minY + 1
                  && rOp.maxY <= rSetup.minY + 1
                  && rSetup.maxY <= rUsb.minY + 1
                  && rUsb.maxY < gMon.minY
                  && gMon.maxY <= rMac.minY + 1
                  && gMon.maxY < gExt.minY,
                  "§0.1(\(label)): 侧栏按 操作 -> 监测 -> 扩展 严格分三组")
            check(gExt.maxY <= rRoom.minY + 1 && rRoom.maxY <= rAI.minY + 1 && rAI.maxY < rSettings.minY,
                  "§0.1(\(label)): 联机练习赛与 AI 控制与权限位于扩展分组内且在设置之上")
        } else {
            check(false, "§0.1(\(label)): 侧栏三分组与导航几何上报完整")
        }

        // 2. 右上角 WindowChromeControls 留白与对齐（与状态栏右缘齐平，与页面标题不重叠、不折行）
        if let mainBounds = ly[.mainColumnBounds],
           let titleRect = ly[.headerTitle],
           let chromeRect = ly[.windowChromeControls],
           let statusRect = ly[.statusBar],
           let safetyRect = ly[.safetyBar] {
            let rightInset = mainBounds.maxX - chromeRect.maxX
            let statusRightInset = mainBounds.maxX - statusRect.maxX
            let titleChromeGap = chromeRect.minX - titleRect.maxX
            let verticalCenterDelta = abs(chromeRect.midY - titleRect.midY)
            if snapshotDir != nil {
                print("LAYOUT_METRICS \(label) chrome=\(chromeRect) title=\(titleRect) status=\(statusRect) rightInset=\(rightInset) statusRightInset=\(statusRightInset) topInset=\(chromeRect.minY) gap=\(titleChromeGap)")
            }
            check(abs(rightInset - 24) <= 1.5 && abs(chromeRect.maxX - statusRect.maxX) <= 1.5,
                  "§0.1(\(label)): 右上角控件右留白 24pt 且与状态栏右缘齐平（rightInset=\(rightInset), statusRightInset=\(statusRightInset)）")
            check(chromeRect.minY >= 14 && verticalCenterDelta <= 2.5,
                  "§0.1(\(label)): 右上角控件顶部留白协调且与页面标题垂直居中（minY=\(chromeRect.minY), centerDelta=\(verticalCenterDelta)）")
            check(titleChromeGap >= 10 && titleRect.height <= 32 && chromeRect.height <= 38,
                  "§0.1(\(label)): 页面标题与右上角控件无重叠、无折行截断（gap=\(titleChromeGap), titleH=\(titleRect.height), chromeH=\(chromeRect.height)）")
            check(statusRect.maxY < safetyRect.minY && safetyRect.height >= 64,
                  "§0.1(\(label)): 状态栏与底部安全控制条互不遮挡")
        } else {
            check(false, "§0.1(\(label)): 主栏/标题/右上角控件/状态栏/安全条几何上报完整")
        }

        // 3. 驾驶页：机器人维护位于右栏且在练习赛下方、比赛时间线上方；左右两栏底边齐平；时间线横跨两栏
        if verifyOperationColumns {
            if let leftCol = ly[.operationLeftColumn],
               let rightCol = ly[.operationRightColumn],
               let practice = ly[.operationPracticePanel],
               let maintenance = ly[.operationMaintenancePanel],
               let timeline = ly[.operationTimelinePanel],
               let statusRect = ly[.statusBar] {
                let bottomDelta = abs(leftCol.maxY - rightCol.maxY)
                let scrollerInset = legacyVerticalScrollerInset(of: findMainContentScrollView(in: hosting))
                let expectedTimelineMaxX = statusRect.maxX - scrollerInset
                if snapshotDir != nil {
                    print("OP_METRICS \(label) left=\(leftCol) right=\(rightCol) bottomDelta=\(bottomDelta) maint=\(maintenance) timeline=\(timeline) scrollerInset=\(scrollerInset)")
                }
                check(scrollerInset == 0 || (scrollerInset >= 12 && scrollerInset <= 20),
                      "§0.1(\(label)): 传统纵向滚动条占位在正常 AppKit 范围内（inset=\(scrollerInset)pt）")
                check(leftCol.maxX < rightCol.minX,
                      "§0.1(\(label)): 驾驶页左右两栏并排且无重叠（leftMaxX=\(leftCol.maxX), rightMinX=\(rightCol.minX)）")
                check(maintenance.minX >= rightCol.minX - 1 && maintenance.maxX <= rightCol.maxX + 1,
                      "§0.1(\(label)): 机器人维护位于右栏内（maint=\(maintenance), rightCol=\(rightCol)）")
                check(maintenance.minY >= practice.maxY + 14 && maintenance.maxY <= timeline.minY - 14,
                      "§0.1(\(label)): 机器人维护位于练习赛下方、比赛时间线上方（practiceMaxY=\(practice.maxY), maint=\(maintenance.minY)...\(maintenance.maxY), timelineMinY=\(timeline.minY)）")
                check(bottomDelta <= 1.0,
                      "§0.1(\(label)): 驾驶页左右两栏底边齐平（delta=\(bottomDelta)pt）")
                check(abs(timeline.minX - leftCol.minX) <= 1.0
                      && abs(timeline.maxX - rightCol.maxX) <= 1.0
                      && abs(timeline.minX - statusRect.minX) <= 1.5
                      && abs(timeline.maxX - expectedTimelineMaxX) <= 1.5,
                      "§0.1(\(label)): 比赛时间线横跨两栏并与状态栏左右外缘对齐（timeline=\(timeline.minX)...\(timeline.maxX), cols=\(leftCol.minX)...\(rightCol.maxX), statusMaxX=\(statusRect.maxX), scrollerInset=\(scrollerInset)）")
            } else {
                check(false, "§0.1(\(label)): 驾驶页双栏/维护/时间线几何上报完整")
            }
        }
    }

    let languages: [LanguageMode] = englishTableLoaded ? [.chinese, .english] : [.chinese]
    let (connModel, connSuite) = makeModel(team: 1234, connected: true)
    defer { connSuite.delete() }
    let (enabledModel, enabledSuite) = makeModel(team: 1234, connected: true, enabled: true)
    defer { enabledSuite.delete() }
    let (estopModel, estopSuite) = makeModel(team: 1234, connected: true, estop: true)
    defer { estopSuite.delete() }

    for lang in languages {
        let tag = lang == .english ? "en" : "zh"
        renderCase(label: "op-1180x820-\(tag)-light", size: CGSize(width: 1180, height: 820), scheme: .light, language: lang, page: .operation, model: connModel, badge: .ready, verifyOperationColumns: true)
        renderCase(label: "op-1180x820-\(tag)-dark", size: CGSize(width: 1180, height: 820), scheme: .dark, language: lang, page: .operation, model: connModel, badge: .downloading(68), verifyOperationColumns: true)
        renderCase(label: "op-1040x740-\(tag)-light", size: CGSize(width: 1040, height: 740), scheme: .light, language: lang, page: .operation, model: connModel, badge: .ready, verifyOperationColumns: true)
        renderCase(label: "op-1040x740-\(tag)-dark", size: CGSize(width: 1040, height: 740), scheme: .dark, language: lang, page: .operation, model: connModel, badge: .downloading(68), verifyOperationColumns: true)
        renderCase(label: "room-1180x820-\(tag)-light", size: CGSize(width: 1180, height: 820), scheme: .light, language: lang, page: .room, model: connModel)
        renderCase(label: "room-1040x740-\(tag)-dark", size: CGSize(width: 1040, height: 740), scheme: .dark, language: lang, page: .room, model: connModel)
    }

    let primaryLang: LanguageMode = englishTableLoaded ? .english : .chinese
    let primaryTag = primaryLang == .english ? "en" : "zh"
    renderCase(label: "op-1180x820-\(primaryTag)-enabled-light", size: CGSize(width: 1180, height: 820), scheme: .light, language: primaryLang, page: .operation, model: enabledModel, verifyOperationColumns: true)
    renderCase(label: "op-1180x820-\(primaryTag)-estop-dark", size: CGSize(width: 1180, height: 820), scheme: .dark, language: primaryLang, page: .operation, model: estopModel, verifyOperationColumns: true)

    let hooked = AcceptanceInstanceContext(
        environment: ["MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO": "1", "MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN": "builtin"],
        processEnvironment: [:],
        bundlePath: "/Applications/MatchSticks Driver Station.app"
    )
    renderCase(label: "ai-1040x740-\(primaryTag)-chrome-stress-light", size: CGSize(width: 1040, height: 740), scheme: .light, language: primaryLang, page: .ai, model: connModel, badge: .downloading(84), acceptance: hooked)

    // #714：验证 legacyVerticalScrollerInset 对 overlay / 隐藏 / 可见 legacy 三态的精确判定
    check(legacyVerticalScrollerInset(of: nil) == 0, "#714: nil ScrollView 滚动条占位应为 0")
    let overlayScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    overlayScroll.scrollerStyle = .overlay
    overlayScroll.hasVerticalScroller = true
    overlayScroll.tile()
    check(legacyVerticalScrollerInset(of: overlayScroll) == 0, "#714: overlay 滚动条占位应严格为 0")
    let legacyScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    legacyScroll.scrollerStyle = .legacy
    legacyScroll.hasVerticalScroller = true
    legacyScroll.autohidesScrollers = false
    legacyScroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 1200))
    legacyScroll.tile()
    let measuredLegacy = legacyVerticalScrollerInset(of: legacyScroll)
    check(measuredLegacy >= 12 && measuredLegacy <= 20, "#714: 可见 legacy 滚动条应测得真实轨道宽（actual=\(measuredLegacy)pt）")
    legacyScroll.hasVerticalScroller = false
    legacyScroll.tile()
    check(legacyVerticalScrollerInset(of: legacyScroll) == 0, "#714: 无纵向滚动条的 legacy ScrollView 占位应为 0")
}

// MARK: - 联机模式左侧栏品牌图标切换回归（含真实 RootView + 8 张校准图稿像素核对与 2x 截图导出）

@MainActor
private func multiplayerSidebarBrandIconTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let brandRed = NSColor.red
    let brandBlue = NSColor.blue
    let brandGreen = NSColor.green
    let brandYellow = NSColor.yellow

    func solid(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    let defaultColor = solid(brandRed)
    let defaultMono = solid(brandBlue)
    let wirelessColor = solid(brandGreen)
    let wirelessMono = solid(brandYellow)

    // 1. 合成色块像素级验证：默认 <-> 联机切换、彩色/单色联动、布局零偏移、Dock 保持默认图标
    let suite = TestSettingsSuite.make("org.ghfrc.driverstation.test.brand.wireless")
    defer { suite.delete() }
    let model = DSModel(settingsDefaults: suite.defaults, persistenceEnabled: false)
    var dockImage: NSImage?
    model.appIconCenter.artworkLoader = { $0 == "app-icon-day" ? defaultColor : defaultMono }
    model.appIconCenter.wirelessArtworkLoader = { $0 == "wireless-day" ? wirelessColor : wirelessMono }
    model.appIconCenter.applier = { dockImage = $0 }
    model.iconStyle = .color
    model.iconAppearance = .light
    model.appearanceMode = .light

    let host = NSHostingView(rootView: DriverStationBrandView(model: model, isMultiplayerMode: false).background(DSTheme.sidebar))
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 176, height: 150),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.frame = CGRect(x: 0, y: 0, width: 176, height: 150)
    window.isReleasedWhenClosed = false
    defer {
        window.contentView = nil
        window.close()
    }

    func snapHost() -> NSBitmapImageRep? {
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    guard let defaultSnap = snapHost(),
          let defaultBounds = brandColorBounds(in: defaultSnap, matching: brandRed) else {
        check(false, "wireless brand: default mode renders default color icon")
        return
    }
    check(dockImage === defaultColor, "wireless brand: Dock uses default color icon before multiplayer")

    host.rootView = DriverStationBrandView(model: model, isMultiplayerMode: true).background(DSTheme.sidebar)
    guard let multiplayerSnap = snapHost(),
          let wirelessBounds = brandColorBounds(in: multiplayerSnap, matching: brandGreen) else {
        check(false, "wireless brand: entering multiplayer switches sidebar icon to wireless artwork")
        return
    }
    check(wirelessBounds.top == defaultBounds.top && wirelessBounds.bottom == defaultBounds.bottom,
          "wireless brand: switching to wireless icon keeps exact vertical bounds without layout shift")
    check(dockImage === defaultColor && model.appIconCenter.pushedFileNames.allSatisfy { $0.hasPrefix("app-icon-") },
          "wireless brand: entering multiplayer does not alter Dock icon")

    model.iconStyle = .monochrome
    guard let multiplayerMonoSnap = snapHost(),
          let wirelessMonoBounds = brandColorBounds(in: multiplayerMonoSnap, matching: brandYellow) else {
        check(false, "wireless brand: changing iconStyle in multiplayer renders monochrome wireless artwork")
        return
    }
    check(wirelessMonoBounds.top == defaultBounds.top && wirelessMonoBounds.bottom == defaultBounds.bottom,
          "wireless brand: monochrome wireless artwork keeps exact vertical bounds")
    check(dockImage === defaultMono, "wireless brand: Dock follows monochrome default artwork while sidebar shows monochrome wireless")

    host.rootView = DriverStationBrandView(model: model, isMultiplayerMode: false).background(DSTheme.sidebar)
    guard let backToDefaultSnap = snapHost(),
          brandColorBounds(in: backToDefaultSnap, matching: brandBlue) != nil else {
        check(false, "wireless brand: exiting multiplayer restores default monochrome icon")
        return
    }

    // 2. 端到端 RootView + PracticeRoomState + 真实 8 张校准 PNG 像素差异与恢复核对
    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let iconsDir = repositoryRoot.appendingPathComponent("Sources/MatchSticksDriverStaion/Resources/AppIcons")
    let previousSkipChrome = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"]
    setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", "1", 1)
    defer {
        if let previousSkipChrome {
            setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", previousSkipChrome, 1)
        } else {
            unsetenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY")
        }
    }

    let snapshotDir: URL? = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_WIRELESS_BRAND_SNAPSHOT_DIR"].flatMap { raw in
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = URL(fileURLWithPath: trimmed, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    let rootSuite = TestSettingsSuite.make("org.ghfrc.driverstation.test.brand.wireless.root")
    defer { rootSuite.delete() }
    let rootModel = DSModel(settingsDefaults: rootSuite.defaults, persistenceEnabled: false) { center in
        center.artworkLoader = { NSImage(contentsOf: iconsDir.appendingPathComponent("\($0).png")) }
        center.wirelessArtworkLoader = { NSImage(contentsOf: iconsDir.appendingPathComponent("\($0).png")) }
        center.systemDarkProvider = { false }
        center.applier = { _ in }
    }
    rootModel.teamNumber = 2590
    rootModel.iconStyle = .color
    rootModel.iconAppearance = .light

    let rootSize = CGSize(width: 1040, height: 740)
    func capture2x(_ hosting: NSView, _ win: NSWindow, snapshotName: String? = nil) -> NSBitmapImageRep? {
        win.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        win.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(rootSize.width * 2),
            pixelsHigh: Int(rootSize.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: 2, y: 2)
        hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
        NSGraphicsContext.restoreGraphicsState()
        if let snapshotDir, let snapshotName, let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: snapshotDir.appendingPathComponent("\(snapshotName)@2x.png"))
        }
        return rep
    }

    func renderRoot2x(page: RootView.Page, scheme: ColorScheme, inMultiplayer: Bool, snapshotName: String? = nil) -> NSBitmapImageRep? {
        let localRoom = PracticeRoomState()
        if inMultiplayer { localRoom.enterPreviewMode() }
        defer { localRoom.shutdown() }
        let rootView = RootView(model: rootModel, updates: UpdateCenter(), windowFlow: DriverStationWindowFlow(),
                                initialPage: page, room: localRoom)
            .environment(\.colorScheme, scheme)
        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: rootSize),
                           styleMask: .borderless, backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        win.contentView = hosting
        defer {
            win.contentView = nil
            win.close()
        }
        return capture2x(hosting, win, snapshotName: snapshotName)
    }

    // 对比顶部左侧栏品牌图标 2x 区域（x: 130..<262, y: 50..<176）像素变化率
    func iconRegionDiffCount(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Int {
        var diffs = 0
        for y in 50..<176 {
            for x in 130..<262 {
                if let ca = a.colorAt(x: x, y: y), let cb = b.colorAt(x: x, y: y) {
                    let delta = abs(ca.redComponent - cb.redComponent)
                        + abs(ca.greenComponent - cb.greenComponent)
                        + abs(ca.blueComponent - cb.blueComponent)
                    if delta > 0.15 { diffs += 1 }
                }
            }
        }
        return diffs
    }

    // 2a. 同一存活 RootView 内活体切换：默认 -> 进入联机模式 -> 退出联机模式（不重建窗口，直接验证 @Observable 实时刷新）
    let liveRoom = PracticeRoomState()
    let liveRoot = RootView(model: rootModel, updates: UpdateCenter(), windowFlow: DriverStationWindowFlow(),
                            initialPage: .operation, room: liveRoom)
        .environment(\.colorScheme, .light)
    let liveHosting = NSHostingView(rootView: liveRoot)
    liveHosting.sizingOptions = []
    let liveWin = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: rootSize),
                           styleMask: .borderless, backing: .buffered, defer: false)
    liveWin.isReleasedWhenClosed = false
    liveWin.appearance = NSAppearance(named: .aqua)
    liveWin.contentView = liveHosting
    defer {
        liveWin.contentView = nil
        liveWin.close()
        liveRoom.shutdown()
    }

    check(!liveRoom.isInRoom, "wireless root: room initially outside multiplayer mode")
    guard let beforeRoomOnOp = capture2x(liveHosting, liveWin, snapshotName: "brand-default-op-light") else {
        check(false, "wireless root: renders default state snapshot")
        return
    }

    liveRoom.enterPreviewMode()
    check(liveRoom.isInRoom, "wireless root: entering preview room activates multiplayer mode")
    guard let inRoomOnOp = capture2x(liveHosting, liveWin, snapshotName: "brand-wireless-op-light") else {
        check(false, "wireless root: renders live multiplayer snapshot on Operation page")
        return
    }
    let switchDiff = iconRegionDiffCount(beforeRoomOnOp, inRoomOnOp)
    check(switchDiff > 1500,
          "wireless root: entering multiplayer room visibly changes sidebar brand icon pixels on Operation page (diff=\(switchDiff))")

    liveRoom.exitPreviewMode()
    check(!liveRoom.isInRoom, "wireless root: exiting room deactivates multiplayer mode")
    guard let afterExitOnOp = capture2x(liveHosting, liveWin, snapshotName: "brand-restored-op-light") else {
        check(false, "wireless root: renders restored default snapshot")
        return
    }
    check(iconRegionDiffCount(beforeRoomOnOp, afterExitOnOp) == 0,
          "wireless root: exiting multiplayer room restores default brand icon pixel-for-pixel")

    // 2b. 独立页面/外观对照：未入房入口页保持默认；入房后 Room 与 Operation 页图标完全一致；深色与单色正常渲染
    guard let beforeRoomOnRoomEntry = renderRoot2x(page: .room, scheme: .light, inMultiplayer: false, snapshotName: "brand-default-room-entry-light"),
          let inRoomOnRoom = renderRoot2x(page: .room, scheme: .light, inMultiplayer: true, snapshotName: "brand-wireless-room-light") else {
        check(false, "wireless root: renders room entry and multiplayer room snapshots")
        return
    }
    check(iconRegionDiffCount(beforeRoomOnOp, beforeRoomOnRoomEntry) == 0,
          "wireless root: viewing Multiplayer entry page before joining/creating room keeps default brand icon")
    check(iconRegionDiffCount(inRoomOnRoom, inRoomOnOp) == 0,
          "wireless root: wireless sidebar brand icon stays identical across Room and Operation pages while in room")

    rootModel.iconAppearance = .dark
    let inRoomDark = renderRoot2x(page: .room, scheme: .dark, inMultiplayer: true, snapshotName: "brand-wireless-room-dark")
    check(inRoomDark != nil, "wireless root: renders dark wireless sidebar snapshot")
    rootModel.iconStyle = .monochrome
    rootModel.iconAppearance = .light
    let inRoomMono = renderRoot2x(page: .room, scheme: .light, inMultiplayer: true, snapshotName: "brand-wireless-room-mono-light")
    check(inRoomMono != nil, "wireless root: renders monochrome wireless sidebar snapshot")
    rootModel.iconAppearance = .dark
    let inRoomMonoDark = renderRoot2x(page: .room, scheme: .dark, inMultiplayer: true, snapshotName: "brand-wireless-room-mono-dark")
    check(inRoomMonoDark != nil, "wireless root: renders monochrome dark wireless sidebar snapshot")
}
