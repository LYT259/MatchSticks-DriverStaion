import AppKit
import Foundation
import Observation
import SceneKit
import SwiftUI
import DSCore

func gamepadSkinPickerTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    let auto = DSSelectOption<GamepadSkin?>(value: nil, label: "Auto-Detect (current: PS5 DualSense)")
    let options = [auto] + GamepadSkin.selectableSkins.map {
        DSSelectOption(value: Optional($0), label: $0.displayName)
    }
    func search(_ query: String) -> [GamepadSkin?] {
        DSSelectControl<GamepadSkin?>.filter(options: options, query: query) {
            $0?.searchableText ?? tx("自动识别 自动检测 自动 Auto Detect")
        }.map(\.value)
    }
    check(search("") == options.map(\.value), "空查询恢复自动、通用与所有具体型号")
    check(options[0].value == nil && options[1].value == .generic,
          "自动识别第一，通用第二，未连接时也显示真实生效型号")
    check(search("PS") == [.dualshock4, .dualsense].map(Optional.some),
          "PS 系列只显示 PS4 与 PS5")
    check(search("PS1").isEmpty && search("PS3").isEmpty, "已移除的 PS 旧型号不再出现在搜索结果")
    check(search(" pS 4 ") == [.dualshock4], "搜索忽略首尾空格、大小写与名称内空格")
    check(search("PlayStation").count == 2, "PlayStation 英文别名只覆盖保留的两代")
    check(search("DualSense") == [.dualsense], "DualSense 别名精确命中 PS5")
    check(search(testFixtureText("冰原狼", "Direwolf")) == [.direwolf4], "冰原狼搜索只保留四代")
    check(search("Direwolf 4") == [.direwolf4], "英文型号与代数可组合搜索")
    check(search("Direwolf 2").isEmpty, "已移除的冰原狼旧型号不再出现")
    check(search("Logitech").contains(.f310) && search("Logitech").contains(.extreme3DPro),
          "罗技英文名可找到 F310 与飞行摇杆")
    check(search("不存在的型号").isEmpty, "无结果查询返回空列表")
    check(search(tx("自动识别")) == [nil], "自动项可通过当前语言的显示名找到")
}

// MARK: 手柄造型即时刷新（2026-11-29 用户报告：下拉改型号后要动一下摇杆/按键才换图）

/// 修复前改覆盖只写设置、没有可观察状态变化，读取造型的视图直到轴/按键数值变化才顺带重画。

/// 测试用 PS4 设备快照（模型与 USB 页只认 HIDDeviceSnapshot）。
@MainActor
private func gamepadTestPS4(uniqueID: String) -> HIDDeviceSnapshot {
    HIDDeviceSnapshot(uniqueID: uniqueID, name: "Wireless Controller",
                      vendorID: 0x054C, productID: 0x05C4,
                      axes: [0], axisUsages: [0x30], buttons: 0, buttonCount: 14, povs: [-1],
                      isXbox: false, mode: .directInput,
                      polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false),
                      usbLocationID: nil)
}

@MainActor
private func gamepadTestDescendants(_ view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap(gamepadTestDescendants)
}

/// 托管视图里的三维摇杆场景（左右各一）。
@MainActor
private func gamepadTestSceneViews(in view: NSView) -> [ThumbstickSceneView] {
    gamepadTestDescendants(view).compactMap { $0 as? ThumbstickSceneView }
}

@MainActor
private func gamepadTestImageSize(named name: String, in scene: SCNScene?) -> CGSize? {
    guard let contents = scene?.rootNode.childNode(withName: name, recursively: false)?
        .geometry?.materials.first?.diffuse.contents,
        CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
    let image = contents as! CGImage
    return CGSize(width: image.width, height: image.height)
}

/// 左侧使用整张机身图，右侧只使用井口周围的面板；右侧不得再挂整张机身图。
@MainActor
private func gamepadTestPanelImageSizes(in view: NSView) -> (body: CGSize, rim: CGSize)? {
    let scenes = gamepadTestSceneViews(in: view)
    guard scenes.count == 2 else { return nil }
    var body: CGSize?
    var rim: CGSize?
    for scene in scenes {
        let bodyImage = gamepadTestImageSize(named: "body", in: scene.scene)
        let rimImage = gamepadTestImageSize(named: "socketRim", in: scene.scene)
        if let bodyImage, rimImage == nil {
            guard body == nil else { return nil }
            body = bodyImage
        } else if let rimImage, bodyImage == nil {
            guard rim == nil else { return nil }
            rim = rimImage
        } else {
            return nil
        }
    }
    guard let body, let rim else { return nil }
    return (body, rim)
}

private func gamepadTestExpectedPanelImageSizes(for spec: GamepadArtworkSpec) -> (body: CGSize, rim: CGSize)? {
    guard let sourceWell = spec.regions[.rightStick], let cap = spec.regions[.rightStickCap] else { return nil }
    let imageBounds = CGRect(origin: .zero, size: spec.referenceSize)
    let surrounds = sourceWell.insetBy(dx: -cap.width / 2, dy: -cap.height / 2).integral.intersection(imageBounds)
    return (spec.referenceSize, surrounds.size)
}

@MainActor
private func gamepadTestPanelImagesMatch(in view: NSView, spec: GamepadArtworkSpec) -> Bool {
    guard let actual = gamepadTestPanelImageSizes(in: view),
          let expected = gamepadTestExpectedPanelImageSizes(for: spec) else { return false }
    return actual.body == expected.body && actual.rim == expected.rim
}

@MainActor
private func gamepadTestShowOnTargetScreen(_ window: NSWindow) -> Bool {
    WindowScreenPolicy.place(window)
    window.orderFront(nil)
    guard let target = WindowScreenPolicy.targetScreen(), window.screen === target else { return false }
    return target.visibleFrame.contains(window.frame)
}

@MainActor
private func gamepadTestSettle(_ seconds: TimeInterval = 0.2) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

/// 模型层与托管造型视图：改覆盖即通知读取造型 / 标题 / 覆盖值的视图，图片当场换。
@MainActor
func gamepadSkinOverrideRefreshTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    final class Flag: @unchecked Sendable { var raised = false }
    final class SkinReadProbeState {
        var evaluations = 0
        var skin: GamepadSkin?
    }
    /// 与 JoystickCard.skinSection 同一读法：造型来自 model.gamepadSkin(for:)。
    struct SkinReadProbe: View {
        let model: DSModel
        let slot: JoystickSlot
        let state: SkinReadProbeState
        var body: some View {
            state.evaluations += 1
            let skin = model.gamepadSkin(for: slot)
            state.skin = skin
            return GamepadSkinScaled(skin: skin,
                state: GamepadLayout.layout(for: skin).state(for: GamepadSample(slot: slot)))
        }
    }

    let model = DSModel()
    model.hidPoller = { [gamepadTestPS4(uniqueID: "ps4-skin-refresh:s")] }
    model.pollAndPublishSnapshot()
    guard let slot = model.joystickSlots.first else {
        check(false, "即时刷新测试前 PS4 槽位已就绪")
        return
    }
    check(model.gamepadSkin(for: slot) == .dualshock4, "PS4 默认自动识别为 PS4 造型")
    defer { model.setGamepadSkinOverride(nil, for: slot) }

    // 入口登记：卡片读造型、读标题、读覆盖值，三个入口都要在改型号时通知依赖它们的视图。
    func notifiedWhenOverrideChanges(_ read: () -> Void) -> Bool {
        let flag = Flag()
        withObservationTracking(read, onChange: { flag.raised = true })
        model.setGamepadSkinOverride(.xboxSeries, for: slot)
        return flag.raised
    }
    check(notifiedWhenOverrideChanges { _ = model.gamepadSkin(for: slot) },
          "读取生效造型的视图在改型号时收到重画通知")
    check(notifiedWhenOverrideChanges { _ = model.gamepadDisplayName(for: slot) },
          "读取型号标题的视图在改型号时收到重画通知")
    check(notifiedWhenOverrideChanges { _ = model.gamepadSkinOverride(for: slot) },
          "读取手动覆盖值的视图在改型号时收到重画通知")
    let autoFlag = Flag()
    withObservationTracking({ _ = model.gamepadSkin(for: slot) }, onChange: { autoFlag.raised = true })
    model.setGamepadSkinOverride(nil, for: slot)
    check(autoFlag.raised, "改回自动识别时同样发出重画通知")

    let probe = SkinReadProbeState()
    let host = NSHostingView(rootView: SkinReadProbe(model: model, slot: slot, state: probe)
        .frame(width: 520, height: 400))
    host.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 520, height: 400),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    window.isReleasedWhenClosed = false
    check(gamepadTestShowOnTargetScreen(window), "即时刷新测试窗口落在目标屏可见区")
    defer { window.orderOut(nil); window.close() }
    host.layoutSubtreeIfNeeded()
    host.display()
    gamepadTestSettle()
    func panelImagesMatch(_ skin: GamepadSkin) -> Bool {
        gamepadTestPanelImagesMatch(in: host, spec: GamepadArtworkCatalog.spec(for: skin))
    }
    check(probe.skin == .dualshock4 && panelImagesMatch(.dualshock4),
          "托管的手柄造型首帧左右场景分别画出 PS4 机身与井口面板")

    // 改型号：不重新发布槽位，也没有任何轴/按键输入。
    let evaluationsBefore = probe.evaluations
    model.setGamepadSkinOverride(.xboxSeries, for: slot)
    gamepadTestSettle()
    check(probe.evaluations > evaluationsBefore, "改型号后读取造型的视图立即重画，不等待轴/按键变化")
    check(probe.skin == .xboxSeries && panelImagesMatch(.xboxSeries),
          "重画后左右三维摇杆场景当场换成 Xbox 机身与井口面板")

    let evaluationsXbox = probe.evaluations
    model.setGamepadSkinOverride(nil, for: slot)
    gamepadTestSettle()
    check(probe.evaluations > evaluationsXbox && probe.skin == .dualshock4 &&
          panelImagesMatch(.dualshock4),
          "改回自动识别后左右场景立即恢复 PS4 机身与井口面板")
}

/// 真实界面路径（用户的复现步骤）：托管 USB 设备页 → 在辅助功能树里找到槽位卡的
/// 「手柄造型」下拉 → 点开 → 输入 → 回车。全程不发布槽位、不产生轴/按键输入，
/// 卡片上的手柄图片必须当场换掉。
@MainActor
func gamepadSkinPickerCardRefreshTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    /// SwiftUI 的辅助功能树仅在辅助技术接入后才构建（同 GitHubStarButtonTests）；只影响本测试进程。
    func setEnhancedUserInterface(_ enabled: Bool) {
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        guard NSApp.responds(to: selector) else { return }
        _ = NSApp.perform(selector, with: NSNumber(value: enabled), with: "AXEnhancedUserInterface")
    }
    /// SwiftUI 的 AccessibilityNode 以 ObjC 非正式协议响应 AX getter（Swift 侧不可 as? 转换），按 selector 动态读取。
    func axAttribute(_ element: AnyObject, _ getter: String) -> Any? {
        let selector = NSSelectorFromString(getter)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }
    func axNode(role: String?, label: String? = nil, labelPrefix: String? = nil,
                in object: Any, depth: Int = 0) -> AnyObject? {
        guard depth < 40 else { return nil }
        let element = object as AnyObject
        let nodeRole = axAttribute(element, "accessibilityRole") as? String
        let nodeLabel = axAttribute(element, "accessibilityLabel") as? String
        let roleMatches = role.map { nodeRole == $0 } ?? true
        let labelMatches: Bool
        if let label {
            labelMatches = nodeLabel == label
        } else if let labelPrefix {
            labelMatches = nodeLabel?.hasPrefix(labelPrefix) ?? false
        } else {
            labelMatches = true
        }
        if roleMatches && labelMatches { return element }
        for child in axAttribute(element, "accessibilityChildren") as? [Any] ?? [] {
            if let found = axNode(role: role, label: label, labelPrefix: labelPrefix,
                                  in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }
    func axPress(_ element: AnyObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard element.responds(to: selector) else { return false }
        typealias PressIMP = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(element.method(for: selector), to: PressIMP.self)(element, selector)
    }
    /// AX 帧是「主屏左上角为原点、y 向下」的全局坐标；NSWindow 用「左下角为原点」。
    func axCenter(in element: AnyObject, window: NSWindow) -> CGPoint {
        let selector = NSSelectorFromString("accessibilityFrame")
        typealias FrameIMP = @convention(c) (AnyObject, Selector) -> CGRect
        var frame = CGRect.zero
        if element.responds(to: selector) {
            frame = unsafeBitCast(element.method(for: selector), to: FrameIMP.self)(element, selector)
        }
        let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
        return CGPoint(x: frame.midX - window.frame.minX, y: screenTop - frame.midY - window.frame.minY)
    }
    func click(_ element: AnyObject, in window: NSWindow) {
        if axPress(element) { return }
        let point = axCenter(in: element, window: window)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                            timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                                          timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 1, clickCount: 1, pressure: 0) else { return }
        window.makeKey()
        NSApp.postEvent(up, atStart: true)
        NSApp.sendEvent(down)
        if let pending = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
            NSApp.sendEvent(pending)
        }
    }
    func searchField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        return gamepadTestDescendants(view).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
    }
    func visiblePopover(excluding window: NSWindow) -> NSWindow? {
        NSApp.windows.first { $0 !== window && $0.isVisible && searchField(in: $0.contentView) != nil }
    }
    func setQuery(_ query: String, in window: NSWindow) {
        guard let field = searchField(in: window.contentView) else { return }
        field.selectText(nil)
        window.makeKey()
        for character in query {
            let text = String(character)
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil,
                                              characters: text, charactersIgnoringModifiers: text,
                                              isARepeat: false, keyCode: 0) else { continue }
            NSApp.sendEvent(event)
        }
        gamepadTestSettle(0.15)
    }
    func key(_ code: UInt16, _ characters: String, in window: NSWindow) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          characters: characters, charactersIgnoringModifiers: characters,
                                          isARepeat: false, keyCode: code) else { return }
        window.makeKey()
        NSApp.postEvent(event, atStart: false)
        if let pending = NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true) {
            NSApp.sendEvent(pending)
        }
        gamepadTestSettle(0.15)
    }
    /// 在下拉里输入查询词并回车选中首项。
    func pick(_ query: String, triggerLabel: String, in window: NSWindow, host: NSHostingView<USBDevicesView>) -> Bool {
        guard let trigger = axNode(role: NSAccessibility.Role.button.rawValue, label: triggerLabel, in: host) else {
            return false
        }
        click(trigger, in: window)
        gamepadTestSettle()
        guard let popover = visiblePopover(excluding: window),
              let target = WindowScreenPolicy.targetScreen(),
              popover.screen === target, target.visibleFrame.contains(popover.frame) else { return false }
        setQuery(query, in: popover)
        key(36, "\r", in: popover)
        return true
    }

    NSApplication.shared.finishLaunching()
    let previousPolicy = NSApplication.shared.activationPolicy()
    NSApplication.shared.setActivationPolicy(.accessory)
    setEnhancedUserInterface(true)
    defer {
        setEnhancedUserInterface(false)
        NSApplication.shared.setActivationPolicy(previousPolicy)
    }

    let model = DSModel()
    model.hidPoller = { [gamepadTestPS4(uniqueID: "ps4-card-refresh:s")] }
    model.pollAndPublishSnapshot()
    guard let slot = model.joystickSlots.first else {
        check(false, "界面路径测试前 PS4 槽位已就绪")
        return
    }
    defer { model.setGamepadSkinOverride(nil, for: slot) }

    let host = NSHostingView(rootView: USBDevicesView(model: model))
    let window = UITestHostWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1_000, height: 2_400),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    window.isReleasedWhenClosed = false
    check(gamepadTestShowOnTargetScreen(window), "USB 页测试窗口落在目标屏可见区")
    window.layoutIfNeeded()
    host.layoutSubtreeIfNeeded()
    gamepadTestSettle(0.4)
    defer { visiblePopover(excluding: window)?.close(); window.close() }

    func panelImagesMatch(_ skin: GamepadSkin) -> Bool {
        gamepadTestPanelImagesMatch(in: host, spec: GamepadArtworkCatalog.spec(for: skin))
    }
    func artworkLabel() -> String? {
        axNode(role: nil, labelPrefix: txPrefix("手柄造型 · %@"), in: host)
            .flatMap { axAttribute($0, "accessibilityLabel") as? String }
    }
    check(panelImagesMatch(.dualshock4) && artworkLabel() == tx("手柄造型 · %@", GamepadSkin.dualshock4.displayName),
          "USB 设备页首帧：左右场景分别画出自动识别的 PS4 机身与井口面板")

    let pickedXbox = pick("Xbox", triggerLabel: tx("手柄造型"), in: window, host: host)
    check(pickedXbox, "点开槽位卡的「手柄造型」下拉并回车选中 Xbox")
    guard pickedXbox else { return }
    check(visiblePopover(excluding: window) == nil && model.gamepadSkinOverride(for: slot) == .xboxSeries,
          "回车后下拉关闭，手动覆盖写入模型")
    // 没有重新发布槽位，也没有任何轴/按键输入。
    check(panelImagesMatch(.xboxSeries) && artworkLabel() == tx("手柄造型 · %@", GamepadSkin.xboxSeries.displayName),
          "改型号后左右场景当场换成 Xbox 机身与井口面板，不用动摇杆或按键")
    check(axNode(role: NSAccessibility.Role.button.rawValue, label: tx("手柄造型"), in: host)
            .flatMap { axAttribute($0, "accessibilityValue") as? String } == GamepadSkin.xboxSeries.displayName,
          "下拉自己的显示文字同步变成 Xbox")

    let pickedAuto = pick(tx("自动识别"), triggerLabel: tx("手柄造型"), in: window, host: host)
    check(pickedAuto, "再次点开下拉并回车选回自动识别")
    guard pickedAuto else { return }
    check(model.gamepadSkinOverride(for: slot) == nil && panelImagesMatch(.dualshock4) &&
          artworkLabel() == tx("手柄造型 · %@", GamepadSkin.dualshock4.displayName),
          "改回自动识别后左右场景当场恢复 PS4 机身与井口面板")
}
