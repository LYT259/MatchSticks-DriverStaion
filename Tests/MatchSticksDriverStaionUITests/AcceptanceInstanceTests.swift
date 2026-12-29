import AppKit
import SwiftUI
import DSCore

// 自动化测试实例（#619）：带验收钩子启动的实例在窗口上常驻标识；人从 Dock / 访达重新打开它时提示，
// 并可「退出并以正常模式重开」。全程离屏、不派生真实进程、不退出测试进程。
@MainActor
func acceptanceInstanceTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let previousMode = LanguageManager.shared.mode
    let previousAppearance = NSApplication.shared.appearance
    let previousSkipChrome = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"]
    defer {
        LanguageManager.shared.setMode(previousMode)
        NSApplication.shared.appearance = previousAppearance
        setEnhancedUserInterface(false)
        if let previousSkipChrome {
            setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", previousSkipChrome, 1)
        } else {
            unsetenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY")
        }
    }

    let mute = "MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO"
    let screen = "MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN"
    let appBundle = "/Applications/MatchSticks Driver Station.app"

    // 1. 钩子识别：与 SoundOutputMute / WindowScreenPolicy 读同一组变量
    let none = AcceptanceInstancePolicy.Hooks(environment: [:])
    check(!none.isActive && !none.muted && !none.windowPlaced, "没有钩子变量时不是自动化测试实例")
    check(AcceptanceInstancePolicy.Hooks(environment: [mute: "1"]) == AcceptanceInstancePolicy.Hooks(muted: true),
          "静音钩子被识别")
    check(AcceptanceInstancePolicy.Hooks(environment: [screen: "builtin"]) == AcceptanceInstancePolicy.Hooks(windowPlaced: true),
          "落屏钩子被识别")
    check(AcceptanceInstancePolicy.Hooks(environment: [mute: "1", screen: "builtin"]) == AcceptanceInstancePolicy.Hooks(muted: true, windowPlaced: true),
          "两个钩子同时生效")
    check(!AcceptanceInstancePolicy.Hooks(environment: [mute: "0", screen: ""]).isActive, "值为 0 / 空不算开启")
    check(AcceptanceInstancePolicy.Hooks(environment: ["GHDS_MUTE_AUDIO": "1"]).muted, "旧前缀的静音变量同样生效")
    check(AcceptanceInstancePolicy.Hooks(environment: ["MATCHSTICKS_DRIVER_STATION_WINDOW_SCREEN": "builtin"]).windowPlaced,
          "旧前缀的落屏变量同样生效")
    check(WindowScreenPolicy.builtinValue == "builtin", "钩子识别用的字面量与 WindowScreenPolicy.builtinValue 一致")
    for environment in [[mute: "1"], [screen: "builtin"], [mute: "0"]] {
        let hooks = AcceptanceInstancePolicy.Hooks(environment: environment)
        check(hooks.muted == SoundOutputMute.isMuted(environment: environment)
              && hooks.windowPlaced == (WindowScreenPolicy.placement(environment: environment, screens: NSScreen.screens) != nil),
              "钩子识别与播放点 / 落屏处读到的一致：\(environment)")
    }

    // 2. 常驻标识的显示规则
    let hooked = AcceptanceInstanceContext(environment: [mute: "1", screen: "builtin"], processEnvironment: [:], bundlePath: appBundle)
    check(hooked.showsBadge && hooked.hooks == AcceptanceInstancePolicy.Hooks(muted: true, windowPlaced: true),
          "带钩子的实例显示常驻标识")
    check(hooked.canOfferRelaunch, "应用包里运行的实例可以重开")
    let suppressed = AcceptanceInstanceContext(environment: [mute: "1"],
                                               processEnvironment: ["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY": "1"],
                                               bundlePath: appBundle)
    check(!suppressed.showsBadge && suppressed.hooks.isActive, "离屏基准截图抑制标识，但不改钩子状态")
    let plain = AcceptanceInstanceContext(environment: [:], processEnvironment: [:], bundlePath: appBundle)
    check(!plain.showsBadge && !plain.hooks.isActive, "正常启动的实例不显示标识")

    // 3. 文案
    LanguageManager.shared.setMode(.chinese)
    check(AcceptanceInstancePolicy.badgeTitle(AcceptanceInstancePolicy.Hooks(muted: true)) == "自动化测试实例 · 已静音",
          "静音时标识点明已静音")
    check(AcceptanceInstancePolicy.badgeTitle(AcceptanceInstancePolicy.Hooks(windowPlaced: true)) == "自动化测试实例",
          "只落屏未静音时标识只说自动化测试实例")
    check(AcceptanceInstancePolicy.compactBadgeTitle(hooked.hooks) == "已静音", "紧凑形式只说最要紧的那一点")
    check(AcceptanceInstancePolicy.activeHookDescription(hooked.hooks) == "音效静音（音量 0）、窗口只落内建屏",
          "生效钩子按清单列出")
    check(AcceptanceInstancePolicy.reopenMessage(hooked.hooks)
          == "这个窗口是自动化测试启动的实例：音效静音（音量 0）、窗口只落内建屏。日常使用请退出后重新打开。",
          "重新打开提示说明原因与出路")
    check(AcceptanceInstancePolicy.badgeHelp(hooked.hooks).contains("音效静音（音量 0）"),
          "标识的帮助文案带生效钩子")
    check(AcceptanceInstancePolicy.relaunchBlockReason(enabled: true, commConnected: false, estopEngaged: false)
          == "机器人使能中——重开会中断控制包，先失能", "重开门禁的使能条措辞不提更新")
    // 默认全量进程不加载英文资源包，英文只核对 en 表文件：键与译文都在
    let englishTable = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
        "Sources/DSCore/Resources/en.lproj/Localizable.strings"), encoding: .utf8)) ?? ""
    check(!englishTable.isEmpty, "en 表文件可读")
    let english: [(String, String)] = [
        ("自动化测试实例 · 已静音", "Test instance · audio muted"),
        ("自动化测试实例", "Test instance"),
        ("已静音", "Muted"),
        ("音效静音（音量 0）", "sound effects muted (volume 0)"),
        ("窗口只落内建屏", "window placed on the built-in display only"),
        ("这个实例是自动化测试带验收参数启动的：%@。它不是正常使用状态；要正常使用请退出后从访达重新打开。",
         "This instance was launched by an automated test with acceptance hooks: %@. It is not the normal mode; quit and reopen it from Finder to use it normally."),
        ("这个窗口是自动化测试启动的实例：%@。日常使用请退出后重新打开。",
         "This window was launched by an automated test: %@. Quit and reopen it from Finder for normal use."),
        ("机器人使能中——重开会中断控制包，先失能",
         "Robot enabled — relaunching would interrupt control packets; disable first"),
        ("通信活跃（已连接机器人）——重开会中断控制包，先断开连接",
         "Comms active (robot connected) — relaunching would interrupt control packets; disconnect first"),
        ("急停锁存中——复位急停后才能重开", "E-Stop latched — reset E-Stop before relaunching"),
        ("新版本已下载，退出时会自动安装；安装完成后请从访达重新打开",
         "A new version is downloaded and installs when the app quits; reopen it from Finder after the install finishes"),
        ("只有打包在应用包里运行时才能以正常模式重开",
         "Relaunching in normal mode is only available when running from the app bundle"),
        ("退出并以正常模式重开", "Quit and Relaunch in Normal Mode"),
        ("留在此实例", "Stay in This Instance"),
        ("现在不能重开：%@", "Cannot relaunch now: %@"),
    ]
    for (key, value) in english {
        check(englishTable.contains("\"\(key)\" = \"\(value)\";"), "en 表有译文：\(key)")
    }

    // 4. 重新打开：只有带钩子的实例显示提示
    check(!hooked.reopenPromptShown, "启动时不显示提示")
    hooked.noteReopen(hasVisibleWindows: true)
    check(hooked.reopenPromptShown, "带钩子的实例被重新打开 → 显示提示")
    hooked.dismissReopenPrompt()
    check(!hooked.reopenPromptShown, "「留在此实例」收起提示")
    plain.noteReopen(hasVisibleWindows: false)
    check(!plain.reopenPromptShown, "正常启动的实例被重新打开不显示提示")

    // 5. AppKit 的重新打开经代理转交；没接处理器时代理对它「不响应」，SwiftUI 走默认分支
    let delegate = AppLifecycleDelegate()
    let reopenSelector = #selector(NSApplicationDelegate.applicationShouldHandleReopen(_:hasVisibleWindows:))
    check(!delegate.responds(to: reopenSelector), "没接处理器的代理不响应「重新打开」，正常实例保持 SwiftUI 默认行为")
    check(delegate.responds(to: #selector(NSApplicationDelegate.applicationShouldTerminateAfterLastWindowClosed(_:))),
          "其余代理方法照常响应")
    var forwarded: [Bool] = []
    delegate.reopenHandler = { forwarded.append($0) }
    check(delegate.responds(to: reopenSelector), "接了处理器的代理响应「重新打开」")
    check(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true),
          "重新打开照常返回 true")
    check(forwarded == [true], "代理把重新打开（含可见窗口标记）转交给处理器")
    check(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false) && forwarded == [true, false],
          "没有可见窗口的重新打开同样转交")
    check(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared),
          "最后一个窗口关闭即退出的既有行为不变")

    // 5b. 接管后的窗口还原：有 Mini 带 Mini，没有 Mini 带主窗口；show 可注入、不上屏
    let flow = DriverStationWindowFlow()
    let mainWindow = OffscreenBitmapWindow(size: CGSize(width: 400, height: 300))
    let miniWindow = OffscreenBitmapWindow(size: CGSize(width: 400, height: 120))
    var shown: [ObjectIdentifier] = []
    flow.noteMainWindowAttached(mainWindow)
    flow.restoreVisibleWindowForReopen { shown.append(ObjectIdentifier($0)) }
    check(shown == [ObjectIdentifier(mainWindow)], "只有主窗口时带回主窗口")
    flow.noteMiniWindowAttached(miniWindow)
    flow.restoreVisibleWindowForReopen { shown.append(ObjectIdentifier($0)) }
    check(shown == [ObjectIdentifier(mainWindow), ObjectIdentifier(miniWindow)], "有 Mini 时带回 Mini")
    check(!mainWindow.isVisible && !miniWindow.isVisible, "还原动作只经注入的 show，测试不上屏")
    mainWindow.close()
    miniWindow.close()

    // 6. 重开门禁：与更新重启同一判定，全 8 组合一致
    for enabled in [false, true] {
        for connected in [false, true] {
            for estop in [false, true] {
                let mine = AcceptanceInstancePolicy.relaunchBlockReason(enabled: enabled, commConnected: connected, estopEngaged: estop)
                let reference = UpdateSafetyGate.evaluate(
                    UpdateSafetyGate.State(enabled: enabled, commConnected: connected, estopEngaged: estop))
                var referenceAllows = false
                if case .allow = reference { referenceAllows = true }
                check((mine == nil) == referenceAllows,
                      "重开门禁与 UpdateSafetyGate 判定一致（enabled=\(enabled) connected=\(connected) estop=\(estop)）")
            }
        }
    }
    let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    check(hooked.relaunchBlockReason(model: model, updateReady: false) == nil, "空闲实例可以重开")
    check(hooked.relaunchBlockReason(model: model, updateReady: true) != nil, "新版本已就绪（退出即安装）时不重开")
    let bare = AcceptanceInstanceContext(environment: [mute: "1"], processEnvironment: [:],
                                         bundlePath: "/tmp/bare/MatchSticksDriverStaion")
    check(!bare.canOfferRelaunch && bare.relaunchBlockReason(model: model, updateReady: false) != nil,
          "裸跑的可执行文件不能重开")
    model.commState = .connected(host: "127.0.0.1")
    check(hooked.relaunchBlockReason(model: model, updateReady: false) != nil, "已连接机器人时不能重开")
    model.commState = .idle
    model.triggerEstop()
    check(hooked.relaunchBlockReason(model: model, updateReady: false) != nil, "急停锁存时不能重开")

    // 7. 以正常模式重开（注入：不派生真实进程、不退出）
    var spawned: [(executable: String, arguments: [String], environment: [String: String])] = []
    var terminated = 0
    hooked.spawnForTest = { spawned.append(($0, $1, $2)) }
    hooked.terminateForTest = { terminated += 1 }
    hooked.noteReopen(hasVisibleWindows: true)
    check(hooked.relaunchInNormalMode(pid: 4242) && terminated == 1 && hooked.relaunchAttempts == 1 && !hooked.reopenPromptShown,
          "重开：派生一次、退出一次、收起提示")
    guard spawned.count == 1 else {
        check(false, "重开只派生一个 helper（实际 \(spawned.count)）")
        return
    }
    check(spawned[0].executable == "/bin/sh" && spawned[0].environment == AcceptanceInstanceContext.helperEnvironment,
          "helper 由 /bin/sh 运行，自身不带测试变量")
    let arguments = spawned[0].arguments
    check(arguments[0] == "-c" && arguments[2] == "matchsticks-relaunch" && arguments[3] == "4242"
          && arguments[4] == appBundle && arguments[5] == "150",
          "helper 参数：等 PID 4242、启动原应用包、最多等 150 拍（30 秒）")
    let script = arguments[1]
    check(script.contains("while kill -0 \"$1\" 2>/dev/null && [ \"$i\" -lt \"$3\" ]"),
          "helper 先等本进程真正退出")
    check(script.contains("[ \"$i\" -lt \"$3\" ] || exit 0"), "等不到退出就放弃，不迟到启动")
    check(script.contains("exec /usr/bin/env -i \"$@\" /usr/bin/open \"$bundle\""),
          "helper 以空环境启动同一份应用（open 会把调用方环境传给新进程）")
    check(!script.contains("--env") && !script.contains("open -n"), "不带验收变量，也不强制多开")
    let variables = Array(arguments.dropFirst(6))
    check(!variables.isEmpty && variables == variables.sorted(), "环境按 KEY=VALUE 走位置参数，按键名排序")
    check(!variables.contains { $0.hasPrefix("MATCHSTICKS_") || $0.hasPrefix("GHDS_") },
          "正常模式的环境不含任何测试 / 验收变量")
    var environment: [String: String] = [:]
    for variable in variables {
        guard let separator = variable.firstIndex(of: "=") else { continue }
        environment[String(variable[..<separator])] = String(variable[variable.index(after: separator)...])
    }
    check(environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin" && environment["COMMAND_MODE"] == "unix2003",
          "正常模式带登录会话给 GUI 应用的基线变量")
    check(environment["XPC_FLAGS"] == nil && environment["XPC_SERVICE_NAME"] == nil,
          "XPC_FLAGS / XPC_SERVICE_NAME 不设，交给 launchd 补默认值（与访达启动一致；带 0x0 / 0 会盖掉）")
    check(!environment.values.contains(""), "正常模式的环境没有空值（空值不传给 env -i）")
    let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) }
    check(environment["HOME"] == home && home != "/fake", "HOME 取自用户记录")
    check(environment["USER"] == NSUserName() && environment["LOGNAME"] == NSUserName(), "用户名取自用户记录")
    if let temporary = environment["TMPDIR"] {
        check(temporary.hasSuffix("/") && FileManager.default.fileExists(atPath: temporary),
              "TMPDIR 存在且以 / 结尾（\(temporary)）")
    } else {
        check(false, "TMPDIR 应由 confstr 给出")
    }
    let scrubbed = AcceptanceInstancePolicy.normalLaunchEnvironment(
        current: ["HOME": "/fake", mute: "1", "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0"])
    check(scrubbed["__CF_USER_TEXT_ENCODING"] == "0x1F5:0x0:0x0" && scrubbed[mute] == nil && scrubbed["HOME"] == home,
          "当前环境的测试变量不进入正常模式；被改写的 HOME 不影响")
    check(AcceptanceInstancePolicy.normalLaunchEnvironment(current: [:])["__CF_USER_TEXT_ENCODING"] == nil
          && AcceptanceInstancePolicy.normalLaunchEnvironment(current: [:])["SSH_AUTH_SOCK"] == nil,
          "会话专属变量当前进程没有就不设")
    let sortedArguments = AcceptanceInstancePolicy.relaunchHelperArguments(
        pid: 7, bundlePath: "/A.app", environment: ["B": "2", "A": "1"], maximumWaitSeconds: 0.1)
    check(Array(sortedArguments.suffix(2)) == ["A=1", "B=2"] && sortedArguments[5] == "1",
          "参数排序稳定，等待上限至少 1 拍")
    let spaced = AcceptanceInstancePolicy.relaunchHelperArguments(
        pid: 7, bundlePath: "/Applications/DS Test Relaunch 1229.app", environment: ["K": "a b"])
    check(spaced.contains("/Applications/DS Test Relaunch 1229.app") && spaced.contains("K=a b")
          && !spaced[1].contains("DS Test Relaunch"),
          "带空格的路径与值不会被拆开，也不进入脚本体")

    // 8. 渲染：标识与提示只在带钩子的上下文出现；按钮行为
    setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", "1", 1)
    setEnhancedUserInterface(true)
    func hostRoot(_ context: AcceptanceInstanceContext?, model: DSModel) -> (window: NSWindow, host: NSHostingView<RootView>) {
        let host = NSHostingView(rootView: RootView(model: model, updates: UpdateCenter(),
                                                    windowFlow: DriverStationWindowFlow(), acceptance: context))
        // 带标题栏的离屏窗口：RootView 的双击监视器会查 titlebarAccessoryViewControllers，无边框窗口上这一查询会抛异常。
        let window = OffscreenBitmapWindow(size: CGSize(width: 1180, height: 820), styleMask: [.titled])
        window.contentView = host
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        check(!window.isVisible, "RootView 宿主窗口保持离屏")
        return (window, host)
    }
    func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.12)) }
    let idleModel = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    let plainHost = hostRoot(nil, model: idleModel)
    check(node("acceptance-instance-badge", in: plainHost.host) == nil, "不带钩子的 RootView 没有标识")
    check(node("acceptance-reopen-message", in: plainHost.host) == nil, "启动时没有提示")
    // 先摘内容视图再关窗：RootView 的双击监视器随窗口挂载，留着会让后面用例的鼠标松键走到
    // titlebarAccessoryViewControllers（无边框窗口上这一查询会抛异常）。
    plainHost.window.contentView = nil
    plainHost.window.close()

    let renderModel = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    let renderHooks = AcceptanceInstanceContext(environment: [mute: "1", screen: "builtin"], processEnvironment: [:], bundlePath: appBundle)
    let hookedHost = hostRoot(renderHooks, model: renderModel)
    let badge = node("acceptance-instance-badge", in: hookedHost.host)
    check(badge != nil, "带钩子的 RootView 标题行有常驻标识")
    check(badge.flatMap { axValue($0, "accessibilityLabel") as? String } == "自动化测试实例 · 已静音",
          "标识的无障碍名称就是标识文案")
    check(node("acceptance-reopen-message", in: hookedHost.host) == nil, "未被重新打开时不显示提示")

    var renderTerminated = 0
    var renderSpawned = 0
    renderHooks.spawnForTest = { _, _, _ in renderSpawned += 1 }
    renderHooks.terminateForTest = { renderTerminated += 1 }

    renderHooks.noteReopen(hasVisibleWindows: true)
    settle()
    check(node("acceptance-reopen-message", in: hookedHost.host) != nil, "被重新打开后主窗口显示提示")
    check(node("acceptance-relaunch-blocked-reason", in: hookedHost.host) == nil, "空闲实例的提示不带被拦原因")
    // 被安全门拦住时：写出原因，按下重开按钮什么都不发生
    renderModel.commState = .connected(host: "127.0.0.1")
    settle()
    let reasonText = node("acceptance-relaunch-blocked-reason", in: hookedHost.host).map { texts(in: $0).joined() } ?? ""
    check(reasonText.contains("现在不能重开：通信活跃"), "提示里写出被拦的原因（实际：\(reasonText)）")
    check(activate(node("acceptance-relaunch-normal", in: hookedHost.host), in: hookedHost.window), "重开按钮可按")
    settle()
    check(renderSpawned == 0 && renderTerminated == 0 && node("acceptance-reopen-message", in: hookedHost.host) != nil,
          "已连接机器人时按重开按钮：不派生、不退出、提示保留")
    renderModel.commState = .idle
    settle()
    check(node("acceptance-relaunch-blocked-reason", in: hookedHost.host) == nil, "断开连接后被拦原因消失")

    check(activate(node("acceptance-stay", in: hookedHost.host), in: hookedHost.window), "能按到「留在此实例」")
    settle()
    check(node("acceptance-reopen-message", in: hookedHost.host) == nil && renderSpawned == 0 && renderTerminated == 0,
          "「留在此实例」只收起提示，不派生、不退出")

    renderHooks.noteReopen(hasVisibleWindows: true)
    settle()
    check(activate(node("acceptance-relaunch-normal", in: hookedHost.host), in: hookedHost.window), "能按到「退出并以正常模式重开」")
    check(renderSpawned == 1 && renderTerminated == 1 && node("acceptance-reopen-message", in: hookedHost.host) == nil,
          "重开按钮派生一次启动器、请求退出、收起提示")
    check(!hookedHost.window.isVisible, "提示的按钮操作全程不把窗口上屏")
    hookedHost.window.contentView = nil
    hookedHost.window.close()

    // 9. Mini 标题栏附属区：紧凑标识，宽度在 768 最小窗口的标题栏里放得下
    let miniModel = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    let miniContent = HStack(spacing: 8) {
        AcceptanceInstanceBadge(hooks: AcceptanceInstancePolicy.Hooks(muted: true), compact: true)
        MiniChromeControls(model: miniModel, windowFlow: DriverStationWindowFlow())
    }
    let miniHost = NSHostingView(rootView: miniContent)
    let accessoryWindow = OffscreenBitmapWindow(size: CGSize(width: 768, height: 60))
    accessoryWindow.contentView = miniHost
    accessoryWindow.layoutIfNeeded()
    miniHost.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    let miniBadge = node("acceptance-instance-badge", in: miniHost)
    check(miniBadge != nil, "Mini 标题栏附属区带常驻标识")
    check(miniBadge.flatMap { axValue($0, "accessibilityLabel") as? String } == "自动化测试实例 · 已静音",
          "紧凑标识的无障碍名称仍是完整文案")
    let miniWidth = miniHost.fittingSize.width
    print("AcceptanceInstance: Mini 标题栏附属区含紧凑标识的适配宽度 = \(Int(miniWidth)) pt（中文）")
    check(miniWidth < 660, "Mini 附属区含标识后在 768 最小窗口的标题栏里放得下（实际 \(Int(miniWidth)) pt）")
    accessoryWindow.contentView = nil
    accessoryWindow.close()

    // 10. 源级守卫：挂载位置与接线
    func source(_ path: String) -> String {
        (try? String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let appSource = source("Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift")
    check(appSource.contains("appDelegate.reopenHandler = acceptance.hooks.isActive"),
          "App 只在带钩子时把代理的重新打开接到实例状态")
    check(appSource.contains("acceptance.noteReopen(hasVisibleWindows: hasVisibleWindows)")
          && appSource.contains("if !hasVisibleWindows { windowFlow.restoreVisibleWindowForReopen() }"),
          "接到的重新打开转给实例状态，没有可见窗口时还原窗口")
    check(appSource.contains("RootView(model: model, updates: updates, windowFlow: windowFlow, acceptance: acceptance)")
          && appSource.contains("MiniView(model: model, flow: windowFlow, updates: updates, acceptance: acceptance)"),
          "主窗口与 Mini 共用同一个实例状态")
    check(appSource.components(separatedBy: "AcceptanceInstanceBadge(hooks: acceptance.hooks").count - 1 == 2
          && appSource.contains("AcceptanceInstanceBadge(hooks: acceptance.hooks, compact: true)"),
          "主窗口标题行用完整标识，Mini 标题栏用紧凑标识")
    check(appSource.contains("AcceptanceReopenPromptOverlay(model: model, updates: updates, context: acceptance)"),
          "主窗口挂了重新打开提示")
    check(source("Sources/MatchSticksDriverStaion/Views/MiniView.swift").contains(
        "AcceptanceReopenPromptOverlay(model: model, updates: updates, context: acceptance)"),
          "Mini 也挂了重新打开提示")
    check(appSource.contains("MiniChromeControls(model: model, windowFlow: windowFlow)"),
          "Mini 标题栏原有控件的挂载写法不变")
    check(!appSource.contains("NSApplication.shared.delegate ="), "仍不经 NSApplication.shared.delegate 直接赋值")
    let policySource = source("Sources/MatchSticksDriverStaion/AcceptanceInstancePolicy.swift")
    if let bodyStart = policySource.range(of: "func relaunchInNormalMode("),
       let bodyEnd = policySource.range(of: "static let helperEnvironment", range: bodyStart.upperBound..<policySource.endIndex) {
        let body = policySource[bodyStart.lowerBound..<bodyEnd.lowerBound]
        check(body.contains("guard Self.spawnDetachedHelper(arguments: arguments) else {")
              && body.range(of: "try? ") == nil,
              "重开先派生启动器，派生失败就地返回")
        if let spawnRange = body.range(of: "guard Self.spawnDetachedHelper(arguments: arguments)"),
           let terminateRange = body.range(of: "if let terminateForTest { terminateForTest() } else { NSApp.terminate(nil) }") {
            check(spawnRange.lowerBound < terminateRange.lowerBound,
                  "重开只在派生启动器之后才请求退出")
        } else {
            check(false, "重开实现里应有派生与退出两步")
        }
    } else {
        check(false, "找不到 relaunchInNormalMode 的函数体")
    }
}

// MARK: - 进程内无障碍树（与 GitHubStarButtonTests 同法：按 selector 读，SwiftUI 节点以 ObjC 非正式协议响应）

/// SwiftUI 的辅助功能树仅在辅助技术接入后才构建；VoiceOver 接入时设置的正是 AXEnhancedUserInterface。
private func setEnhancedUserInterface(_ enabled: Bool) {
    let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    guard NSApp.responds(to: selector) else { return }
    _ = NSApp.perform(selector, with: NSNumber(value: enabled), with: "AXEnhancedUserInterface")
}

@MainActor
private func axValue(_ element: AnyObject, _ getter: String) -> Any? {
    let selector = NSSelectorFromString(getter)
    guard element.responds(to: selector) else { return nil }
    return element.perform(selector)?.takeUnretainedValue()
}

@MainActor
private func node(_ identifier: String, in root: Any) -> AnyObject? {
    firstNode(in: root) { axValue($0, "accessibilityIdentifier") as? String == identifier }
}

/// 节点自身与后代的可见文字：SwiftUI 的 Text 以 value 或 label 暴露。
@MainActor
private func texts(in root: Any) -> [String] {
    var out: [String] = []
    func visit(_ object: Any, depth: Int) {
        guard depth < 32 else { return }
        let element = object as AnyObject
        for getter in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
            if let text = axValue(element, getter) as? String, !text.isEmpty { out.append(text) }
        }
        for child in axValue(element, "accessibilityChildren") as? [Any] ?? [] { visit(child, depth: depth + 1) }
    }
    visit(root, depth: 0)
    return out
}

@MainActor
private func firstNode(in root: Any, where predicate: (AnyObject) -> Bool) -> AnyObject? {
    func visit(_ object: Any, depth: Int) -> AnyObject? {
        guard depth < 120 else { return nil }
        let element = object as AnyObject
        if predicate(element) { return element }
        for child in axValue(element, "accessibilityChildren") as? [Any] ?? [] {
            if let found = visit(child, depth: depth + 1) { return found }
        }
        return nil
    }
    return visit(root, depth: 0)
}

/// 先走无障碍「按下」；节点不响应时在它的无障碍帧中心合成一次点击（离屏窗口，不上屏）。
@MainActor
private func activate(_ element: AnyObject?, in window: NSWindow) -> Bool {
    guard let element else { return false }
    let pressSelector = NSSelectorFromString("accessibilityPerformPress")
    if element.responds(to: pressSelector) {
        typealias PressIMP = @convention(c) (AnyObject, Selector) -> Bool
        if unsafeBitCast(element.method(for: pressSelector), to: PressIMP.self)(element, pressSelector) { return true }
    }
    let frameSelector = NSSelectorFromString("accessibilityFrame")
    guard element.responds(to: frameSelector), let screen = NSScreen.screens.first else { return false }
    typealias FrameIMP = @convention(c) (AnyObject, Selector) -> CGRect
    let frame = unsafeBitCast(element.method(for: frameSelector), to: FrameIMP.self)(element, frameSelector)
    guard frame.width > 0, frame.height > 0 else { return false }
    // 无障碍帧以主屏左上角为原点（y 向下）；AppKit 屏幕坐标以左下角为原点。
    let appKitPoint = CGPoint(x: frame.midX, y: screen.frame.height - frame.midY)
    let point = window.convertPoint(fromScreen: appKitPoint)
    let timestamp = ProcessInfo.processInfo.systemUptime
    guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: timestamp,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
          let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: timestamp + 0.05,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)
    else { return false }
    window.sendEvent(down)
    window.sendEvent(up)
    return true
}
