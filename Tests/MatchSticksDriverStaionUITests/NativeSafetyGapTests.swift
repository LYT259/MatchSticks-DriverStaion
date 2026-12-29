import AppKit
import SwiftUI
import DSCore

// MARK: 2026-12-05 安全审计 P1：原生应用侧行为回归
//
// 手柄拔线归零、机器人回传急停、FIRST 急停方块、Practice 门禁、会话边界、HID 重复 usage。
// 每一项都先在修复前跑出红灯，再由实现转绿（红灯日志见 verification-artifacts/native-safety-gaps/red）。

/// 可变设备流：设备身份（uniqueID / VID:PID）与首轴值都由 id 决定（a=1、b=2、c=3），
/// 与它在流里的先后无关；线上按首轴值辨认座次。
private final class GapStickFeed {
    var ids: [String] = []
    private let sticks: [String: (axis: Float, productID: Int)] = [
        "a": (1, 0x1001), "b": (2, 0x1002), "c": (3, 0x1003),
    ]

    var devices: [HIDDeviceSnapshot] {
        ids.enumerated().compactMap { ordinal, id in
            guard let stick = sticks[id] else { return nil }
            return HIDDeviceSnapshot(uniqueID: "\(id):1:s", name: "Stick \(id)", vendorID: 0x1234,
                                     productID: stick.productID, axes: [stick.axis], axisUsages: [0x30],
                                     buttons: UInt64(1) << ordinal, buttonCount: 4, povs: [-1],
                                     isXbox: false, mode: .directInput,
                                     polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false),
                                     usbLocationID: nil)
        }
    }
}

private final class GapPracticeClock {
    var now: TimeInterval = 1_000
}

/// 已连接、Practice 自动阶段已使能的模型（与 SafetyHardeningTests 的夹具同一配置）。
@MainActor
private func makeGapActivePractice(clock: GapPracticeClock) -> DSModel {
    let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    model.enableDisableSoundsEnabled = false
    model.soundsEnabled = false
    model.practiceCountdownSpeech = CountdownSpeechSpy()
    model.practiceSeasonYear = 2025
    model.practiceStartDelay = 0
    model.practiceAutoTime = 1
    model.practiceDelayTime = 1
    model.practiceTeleopTime = 15
    model.practiceClock = { clock.now }
    model.commState = .connected(host: "127.0.0.1")
    model.startPractice()
    return model
}

private func gapSource(_ path: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

/// 应答包没有公开构造器：按线上字节编码后解出（seq u16 + 版本 + 状态 + trace + 电压 u16 + requestDate）。
private func gapResponse(estop: Bool = false, enabled: Bool = false, voltage: Float = 0) -> NICodec.ResponsePacket? {
    var status = RobotStatus()
    status.estop = estop
    status.enabled = enabled
    var w = ByteWriter()
    w.u16be(1)
    w.u8(NICodec.commVersion)
    w.u8(status.raw)
    w.u8(0)
    w.u16be(UInt16(truncatingIfNeeded: Int((voltage * 256).rounded())))
    w.u8(0)
    guard let packet = NICodec.decodeResponse(w.data) else { return nil }
    return packet
}

/// 把一个应答交给模型；编不出应答包时记一条失败。
@MainActor
private func gapDeliver(_ model: DSModel, estop: Bool = false, enabled: Bool = false, voltage: Float = 0,
                        _ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let packet = gapResponse(estop: estop, enabled: enabled, voltage: voltage) else {
        check(false, "远端急停夹具：应答包编码后可解码")
        return
    }
    model.handleClientEventForTest(.response(packet))
}

/// 固定 6 槽：控制包没有手柄计数字节，数组随手柄数变短时被移除的槽收不到任何 tag，
/// 机器人侧缓存的旧值会一直留着。线上数组必须恒为 6 槽，空槽显式下发中性数据与 type = -1 描述符。
@MainActor
func nativeSafetyGapWireSlotTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    func settle() { Thread.sleep(forTimeInterval: 0.55) }
    /// 通用断言：数据与描述符各 6 项；真实手柄按首轴值对号，其余槽为中性数据 + 空描述符。
    func expectWire(_ model: DSModel, axes: [Float?], _ label: String) {
        let data = model.latestPublishedJoysticks
        let descriptors = model.latestPublishedJoystickDescriptors
        check(data.count == 6 && descriptors.count == 6,
              "\(label)：数据与描述符恒为 6 槽（\(data.count) / \(descriptors.count)）")
        check(data.map { $0.axes.first } == axes, "\(label)：手柄按座次就位（首轴 \(data.map { $0.axes.first })）")
        let empties = zip(data, descriptors).filter { $0.0 == JoystickData() }
        check(empties.allSatisfy { $0.1 == JoystickSlot.emptyDescriptor(index: $0.1.index) },
              "\(label)：空槽下发 type = -1 的空描述符")
        check(descriptors.map(\.index) == Array(0..<6), "\(label)：描述符槽号为 0–5")
    }
    let none: [Float?] = [nil, nil, nil, nil, nil, nil]

    let feed = GapStickFeed()
    let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    model.hidPoller = { feed.devices }

    // 没有手柄：也是 6 个空槽，不是空数组
    model.pollAndPublishSnapshot()
    expectWire(model, axes: none, "无手柄")

    feed.ids = ["a"]
    settle()
    model.pollAndPublishSnapshot()
    expectWire(model, axes: [1, nil, nil, nil, nil, nil], "单只手柄")

    // 唯一手柄拔线：第一帧就显式归零；防抖窗口后重扫仍是 6 个空槽
    feed.ids = []
    model.pollAndPublishSnapshot()
    expectWire(model, axes: none, "唯一手柄拔出后的第一帧")
    settle()
    model.pollAndPublishSnapshot()
    expectWire(model, axes: none, "拔出后重扫")

    // 两只手柄：拔掉末位，再拔掉剩下的；插回时按座次记忆回原槽
    feed.ids = ["a", "b"]
    settle()
    model.pollAndPublishSnapshot()
    expectWire(model, axes: [1, 2, nil, nil, nil, nil], "两只手柄")
    feed.ids = ["a"]
    model.pollAndPublishSnapshot()
    expectWire(model, axes: [1, nil, nil, nil, nil, nil], "末位手柄拔出后的第一帧")
    feed.ids = []
    model.pollAndPublishSnapshot()
    expectWire(model, axes: none, "剩下的手柄也拔出")
    feed.ids = ["b"]
    settle()
    model.pollAndPublishSnapshot()
    expectWire(model, axes: [nil, 2, nil, nil, nil, nil], "插回后回原槽")

    // 槽 5（末位）的手柄拔线：槽 5 必须显式归零
    let tailFeed = GapStickFeed()
    tailFeed.ids = ["c"]
    let tail = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    tail.hidPoller = { tailFeed.devices }
    tail.pollAndPublishSnapshot()
    tail.moveSlot(from: 0, to: 5)
    tail.pollAndPublishSnapshot()
    expectWire(tail, axes: [nil, nil, nil, nil, nil, 3], "手柄拖到槽 5")
    tailFeed.ids = []
    tail.pollAndPublishSnapshot()
    expectWire(tail, axes: none, "槽 5 的手柄拔出后的第一帧")

    // 线上编码：NI / MRC 控制包各 6 个空手柄 tag（可解码），描述符帧 6 条 type = -1
    let niDecoded = NICodec.decodeControl(NICodec.controlPacket(
        seq: 1, control: ControlWord(), request: RequestWord(), alliance: .red1,
        joysticks: tail.latestPublishedJoysticks))?.joysticks
    check(niDecoded?.count == 6 && niDecoded?.allSatisfy { $0 == JoystickData() } == true,
          "NI 控制包：6 个空手柄 tag，逐个可解码")
    let mrcDecoded = MRCPackets.decodeControl(MRCPackets.controlPacket(
        seq: 1, control: MRCControlWord(), alliance: .red1, joysticks: tail.latestPublishedJoysticks))?.joysticks
    check(mrcDecoded?.count == 6 && mrcDecoded?.allSatisfy { $0 == JoystickData() } == true,
          "MRC 控制包：6 个空手柄 tag，逐个可解码")
    let descriptorFrame = NICodec.joystickDescriptorTag(tail.latestPublishedJoystickDescriptors)
    let golden: [UInt8] = [0x00, 0x2B, 0x02] + (0..<6).flatMap { [UInt8($0), 0x00, 0xFF, 0x00, 0x00, 0x00, 0x00] }
    check(Array(descriptorFrame) == golden,
          "TCP 0x02 描述符帧：6 条空描述符（槽号 + type -1），共 \(descriptorFrame.count) 字节")
}

/// 机器人回传急停：当帧失能并中止 Practice，不等 100ms 遥测节流；robotStatus.estop 当帧发布。
@MainActor
func nativeSafetyGapRemoteEstopTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let clock = GapPracticeClock()
    let model = makeGapActivePractice(clock: clock)
    check(model.practiceActive && model.enabled, "远端急停夹具：已连接的 Practice 自动阶段已使能")
    gapDeliver(model, estop: true, enabled: true, voltage: 12.5, check)
    check(!model.enabled && !model.latestPublishedSnapshotEnabled, "远端急停：当帧失能")
    check(!model.practiceActive && model.practicePhase == .finished && !model.practiceTimerScheduledForTest,
          "远端急停：中止 Practice 与计时器")
    check(model.latestPublishedMatchTime == nil, "远端急停：快照里不再带练习用时")
    check(model.remoteEstopReported && model.robotStatus.estop, "远端急停：robotStatus.estop 当帧发布，门禁零延迟生效")
    check(model.dsEvents.last?.text.hasSuffix(tx("机器人回传 E-Stop：已当帧失能并中止练习，机器人解除急停前使能保持锁定。")) == true, "远端急停：日志明确记录")
    check(!model.canEnable && model.enableExplanation == tx("机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。"),
          "远端急停：使能保持锁定并说明原因")
    model.setEnabled(true)
    check(!model.enabled, "远端急停：直接使能被拒绝")
    clock.now += 5
    model.practiceTick()
    check(!model.enabled && !model.practiceActive, "远端急停：之后的阶段边界不会重新使能")
    model.aStop()

    // 非练习的普通使能同样当帧失能
    let driving = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    driving.enableDisableSoundsEnabled = false
    driving.commState = .connected(host: "127.0.0.1")
    driving.setEnabled(true)
    gapDeliver(driving, estop: true, check)
    check(!driving.enabled && !driving.latestPublishedSnapshotEnabled && driving.remoteEstopReported,
          "远端急停：普通使能当帧失能")

    // 遥测节流照旧：只有急停位当帧生效，其余读数仍是 100ms 一次
    let throttled = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    throttled.commState = .connected(host: "127.0.0.1")
    gapDeliver(throttled, voltage: 12.0, check)
    gapDeliver(throttled, voltage: 12.5, check)
    check(throttled.batteryVolts == 12.0, "远端急停：100ms 内的第二个应答仍被节流（电压未刷新）")
    gapDeliver(throttled, estop: true, voltage: 12.9, check)
    check(throttled.robotStatus.estop && throttled.remoteEstopReported, "远端急停：急停位不等节流，当帧生效")
    check(throttled.batteryVolts == 12.0, "远端急停：急停位当帧生效时电压读数仍按节流发布")

    // 本地急停被机器人回显（模拟器就是这样应答）：不重复记一条「机器人回传 E-Stop」
    let echoed = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    echoed.enableDisableSoundsEnabled = false
    echoed.commState = .connected(host: "127.0.0.1")
    echoed.triggerEstop()
    let beforeEcho = echoed.dsEvents.count
    gapDeliver(echoed, estop: true, check)
    check(echoed.estopEngaged && echoed.remoteEstopReported && echoed.dsEvents.count == beforeEcho,
          "远端急停：本地急停的回显不重复记录")
}

/// FIRST 急停方块：锁定态再点不能复位；复位是独立控件。走真实辅助功能树里的点击。
@MainActor
func nativeSafetyGapFirstEstopTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
                                    requireOnScreenWindow: Bool = false) {
    /// SwiftUI 的辅助功能树仅在辅助技术接入后才构建；只影响本测试进程。
    func setEnhancedUserInterface(_ enabled: Bool) {
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        guard NSApp.responds(to: selector) else { return }
        _ = NSApp.perform(selector, with: NSNumber(value: enabled), with: "AXEnhancedUserInterface")
    }
    /// SwiftUI 的 AccessibilityNode 以 ObjC 非正式协议响应 AX getter，按 selector 动态读取。
    func axAttribute(_ element: AnyObject, _ getter: String) -> Any? {
        let selector = NSSelectorFromString(getter)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }
    func findNode(in object: Any, matching: (AnyObject) -> Bool, depth: Int = 0) -> AnyObject? {
        guard depth < 60 else { return nil }
        let element = object as AnyObject
        if matching(element) { return element }
        for child in axAttribute(element, "accessibilityChildren") as? [Any] ?? [] {
            if let found = findNode(in: child, matching: matching, depth: depth + 1) { return found }
        }
        return nil
    }
    func axPress(_ element: AnyObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard element.responds(to: selector) else { return false }
        typealias PressIMP = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(element.method(for: selector), to: PressIMP.self)(element, selector)
    }
    /// 节点的 accessibilityFrame 实测与 NSWindow.frame 同一坐标系（AppKit 屏幕坐标，原点在左下角，
    /// y 向上）。本测试的窗口停在屏幕原点，所以按屏幕坐标换算；不要按「左上角原点、y 向下」翻转，
    /// 那会把点击点算到窗口外面。
    func axCenter(in element: AnyObject, window: NSWindow) -> CGPoint {
        let selector = NSSelectorFromString("accessibilityFrame")
        typealias FrameIMP = @convention(c) (AnyObject, Selector) -> CGRect
        var frame = CGRect.zero
        if element.responds(to: selector) {
            frame = unsafeBitCast(element.method(for: selector), to: FrameIMP.self)(element, selector)
        }
        return CGPoint(x: frame.midX - window.frame.minX, y: frame.midY - window.frame.minY)
    }
    func settle(_ seconds: TimeInterval = 0.3) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
    /// 返回实际走的路径：ax = 辅助功能按压成功；mouse = 回落到真实鼠标点击；none = 没点成。
    /// 不响应交互的格子（辅助功能标成点不动）不走 ax，只用真实鼠标，和用户操作一致。
    @discardableResult
    func press(_ element: AnyObject?, in window: NSWindow, _ name: String, mouseOnly: Bool = false) -> String {
        guard let element else {
            check(false, "FIRST：界面上找不到\(name)")
            return "none"
        }
        if !mouseOnly, axPress(element) { settle(0.15); return "ax" }
        let point = axCenter(in: element, window: window)
        let timestamp = ProcessInfo.processInfo.systemUptime
        // 直接送进窗口（和 RenderStage.click 同一做法）：经 NSApp.sendEvent 时，非激活应用的
        // 第一下会被当成激活点击吃掉，格子收不到。
        for (type, pressure) in [(NSEvent.EventType.leftMouseDown, Float(1)), (.leftMouseUp, Float(0))] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: timestamp, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: pressure)
            else { continue }
            window.sendEvent(event)
        }
        settle(0.15)
        return "mouse"
    }

    NSApplication.shared.finishLaunching()
    let previousPolicy = NSApplication.shared.activationPolicy()
    NSApplication.shared.setActivationPolicy(.accessory)
    setEnhancedUserInterface(true)
    defer {
        setEnhancedUserInterface(false)
        NSApplication.shared.setActivationPolicy(previousPolicy)
    }

    let model = DSModel(settingsDefaults: TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.first-estop").defaults,
                        persistenceEnabled: false, globalStopTap: TestStopTap())
    model.enableDisableSoundsEnabled = false
    model.soundsEnabled = false
    model.practiceCountdownSpeech = CountdownSpeechSpy()
    model.practiceStartDelay = 0
    model.commState = .connected(host: "127.0.0.1")
    var pulses: [RequestWord] = []
    model.requestPulseSenderForTest = { pulses.append($0) }

    // 1280×200：FIRST Driver Station 外观的实际窗口尺寸，和 FIRSTDriverStationTests 的舞台一致。
    let host = NSHostingView(rootView: FIRSTDriverStationView(model: model, flow: DriverStationWindowFlow(),
                                                               refresh: RobotRefreshFlow())
        .frame(width: 1280, height: 200))
    host.frame = NSRect(x: 0, y: 0, width: 1280, height: 200)
    let window = OffscreenBitmapWindow(size: CGSize(width: 1280, height: 200),
                                       styleMask: [.borderless], appearance: .darkAqua)
    window.contentView = host
    if requireOnScreenWindow {
        // 真实窗口模式：按策略落到内建屏（合盖时为主显示器）再显示，显示后回读实际所在屏。
        WindowScreenPolicy.place(window)
        window.orderFront(nil)
        UITestWindowActivityTracker.shared.noteWindowShown(window)
        check(window.screen === WindowScreenPolicy.targetScreen(),
              "the FIRST e-stop accessibility window is shown on the target screen (actual \(window.screen?.localizedName ?? "none"))")
    }
    defer {
        if requireOnScreenWindow {
            window.orderOut(nil)
            UITestWindowActivityTracker.shared.noteWindowHidden(window)
        }
        window.contentView = nil
        window.close()
    }
    window.layoutIfNeeded()
    host.layoutSubtreeIfNeeded()
    settle(requireOnScreenWindow ? 0.25 : 0.08)
    if !requireOnScreenWindow {
        check(!window.isVisible && !NSApp.isActive,
              "the FIRST e-stop accessibility test stays offscreen without stealing focus")
    }

    func label(_ node: AnyObject) -> String? { axAttribute(node, "accessibilityLabel") as? String }
    /// 状态框是 AXStaticText，读数在辅助功能值里（「Teleoperated, Disabled」），不在标签里。
    /// 辅助功能树随显示帧更新：等到出现目标读数为止（最多 1s），不靠固定延时。
    func stateBoxReads(_ text: String) -> Bool {
        func shown(_ node: AnyObject) -> Bool {
            (label(node) ?? "").contains(text) || (axAttribute(node, "accessibilityValue") as? String ?? "").contains(text)
        }
        let deadline = Date().addingTimeInterval(1)
        repeat {
            if findNode(in: host, matching: shown) != nil { return true }
            settle(0.05)
        } while Date() < deadline
        return false
    }
    // 这一页没有鼠标急停键（官方界面的急停是空格键）：大红键已使能时失能、未使能时请求使能，
    // 锁存时只是状态。急停由模型直接触发（界面上走全局空格键或 Mini 标题栏），再真点大红键，
    // 确认它既不复位也不使能，页面上也找不到任何复位控件。
    func bigKey() -> AnyObject? {
        settle()
        return findNode(in: host) {
            let text = label($0) ?? ""
            return (text == "E-Stopped" || text == "Disabled" || text == "Enabled")
                && $0.responds(to: NSSelectorFromString("accessibilityPerformPress"))
        }
    }

    check(stateBoxReads("Disabled"), "FIRST：失能时状态框读 Disabled")
    model.triggerEstop()
    settle()
    check(model.estopEngaged && model.latestPublishedSnapshotEstop, "FIRST：急停锁存建立")
    check(stateBoxReads("E-Stopped"), "FIRST：本地急停锁存时状态框读 E-Stopped")
    check(bigKey().flatMap { label($0) } == "E-Stopped", "FIRST：锁定态大红键的读数是 E-Stopped")
    press(bigKey(), in: window, "大红键")
    check(model.estopEngaged, "FIRST：锁定态点大红键不复位")
    check(!model.enabled && pulses.isEmpty, "FIRST：锁定态点大红键不使能，也不发重启程序请求")
    check(findNode(in: host) { (label($0) ?? "").contains(tr("复位急停")) } == nil,
          "FIRST：主页面没有复位急停的控件")

    // 机器人回传的急停：状态框同样读 E-Stopped，大红键点下去不使能。
    model.resetEstop()
    settle()
    check(!model.estopEngaged, "FIRST：模型复位后锁存解除（复位入口在标题栏，不在这一页）")
    pulses.removeAll()
    model.robotStatus.estop = true
    settle()
    check(stateBoxReads("E-Stopped"), "FIRST：机器人回传急停时状态框读 E-Stopped")
    check(bigKey().flatMap { label($0) } == "E-Stopped", "FIRST：机器人回传急停时大红键的读数是 E-Stopped")
    press(bigKey(), in: window, "大红键")
    check(!model.enabled, "FIRST：机器人回传急停时点大红键不使能")
    model.robotStatus.estop = false

    // Match 格：未连接时点下去进不了 Practice，拒绝原因记进日志，提示文字就是同一条原因。
    // 格子不靠 .disabled 压暗（底色要是官方的灰），拒绝发生在模型里。
    model.commState = .idle
    settle()
    let before = model.dsEvents.count
    let matchButton = findNode(in: host) { label($0) == "Match" }
    let matchPath = press(matchButton, in: window, "Match 格", mouseOnly: requireOnScreenWindow)
    // 日志行带时间戳前缀，所以按后缀比。
    let matchLogged = model.dsEvents.count > before ? model.dsEvents[before...].map(\.text).joined(separator: " | ") : ""
    check(!model.practiceActive && !model.practiceTimerScheduledForTest && model.dsEvents.count == before + 1
              && model.dsEvents.last?.text.hasSuffix(tx("拒绝开始练习：%@", tx("先在「连接」页配置机器人。"))) == true,
          "FIRST：未连接时点 Match 不进入 Practice，并记下拒绝原因（路径 \(matchPath)：\(matchLogged)）")
    let matchHelp = matchButton.flatMap { axAttribute($0, "accessibilityHelp") as? String }
    check(matchHelp == tx("先在「连接」页配置机器人。"), "FIRST：Match 格的提示就是拒绝原因（\(matchHelp ?? "nil")）")
    model.aStop()
}

/// Practice 门禁：未连接 / 远端急停 / 心跳异常 / 本地急停 / Timeout / 急停监听未就绪时拒绝开始，
/// 并在日志里写出真实原因（与 Enable 按钮上的说明一致）。
@MainActor
func nativeSafetyGapPracticeGateTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    func makeModel(_ tap: TestStopTap? = nil) -> DSModel {
        let model = DSModel(persistenceEnabled: false, globalStopTap: tap ?? TestStopTap())
        model.enableDisableSoundsEnabled = false
        model.soundsEnabled = false
        model.practiceCountdownSpeech = CountdownSpeechSpy()
        model.practiceStartDelay = 0
        return model
    }
    func expectRefusal(_ name: String, tap: TestStopTap? = nil, reason: String,
                       configure: (DSModel) -> Void) {
        let model = makeModel(tap)
        configure(model)
        let before = model.dsEvents.count
        model.startPractice()
        check(!model.practiceActive && !model.enabled && !model.practiceTimerScheduledForTest,
              "\(name)：拒绝开始练习")
        let logged = model.dsEvents.dropFirst(before).map(\.text).joined(separator: " | ")
        check(logged.hasSuffix(tx("拒绝开始练习：%@", reason)), "\(name)：日志写出真实原因（\(logged)）")
        check(!model.canStartPractice && model.practiceStartRefusal == reason,
              "\(name)：按钮禁用态与提示文字同源")
        model.aStop()
        model.cancelTimeout()
    }
    expectRefusal("未连接", reason: tx("先在「连接」页配置机器人。")) { _ in }
    expectRefusal("远端急停", reason: tx("机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。")) { model in
        model.commState = .connected(host: "127.0.0.1")
        model.robotStatus.estop = true
    }
    expectRefusal("心跳异常", reason: tx("界面心跳异常，使能输出已冻结。")) { model in
        model.commState = .connected(host: "127.0.0.1")
        model.handleClientEventForTest(.watchdogTripped(frozenSeconds: 0.3))
    }
    expectRefusal("本地急停", reason: tx("急停已锁定；复位将请求重启机器人程序。")) { model in
        model.commState = .connected(host: "127.0.0.1")
        model.triggerEstop()
    }
    expectRefusal("Timeout 进行中", reason: tx("Timeout 进行中")) { model in
        model.commState = .connected(host: "127.0.0.1")
        model.practiceSeasonYear = 2022
        model.startTimeout()
    }
    let denied = TestStopTap(enabled: false)
    denied.permissionGranted = false
    expectRefusal("急停监听未就绪", tap: denied, reason: SafetyGate.globalEstopUnavailableReason) { model in
        model.commState = .connected(host: "127.0.0.1")
    }

    // 对照：条件齐备时正常开始并进入自动阶段
    let ready = makeModel()
    ready.commState = .connected(host: "127.0.0.1")
    check(ready.canStartPractice, "Practice 门禁：条件齐备时按钮可用、提示为空")
    ready.startPractice()
    check(ready.practiceActive && ready.enabled && ready.practiceTimerScheduledForTest, "Practice 门禁：条件齐备时照常开始")
    ready.aStop()
}

/// 会话边界：切换用户 / 熄屏 / 锁屏与睡眠同一处置——通知到达后当帧失能并中止 Practice。
@MainActor
func nativeSafetyGapSessionBoundaryTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // 登记表：三项 NSWorkspace 通知 + 锁屏（loginwindow 发出的分布式通知）
    let registered = DSModel.sessionBoundaryObservers
    check(registered.map(\.name) == [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                                    NSWorkspace.screensDidSleepNotification, Notification.Name("com.apple.screenIsLocked")]
            && registered.map(\.distributed) == [false, false, false, true],
          "会话边界登记表：睡眠 / 切换用户 / 熄屏 + 锁屏（分布式）")
    for boundary in registered {
        let model = makeGapActivePractice(clock: GapPracticeClock())
        var sent = 0
        model.synchronousDisableSenderForTest = { sent += 1 }
        boundary.handle(model)
        check(!model.enabled && !model.practiceActive && !model.practiceTimerScheduledForTest,
              "\(boundary.name.rawValue)：处理函数失能并中止 Practice")
        check(sent == 1 && !model.latestPublishedSnapshotEnabled && model.latestPublishedMatchTime == nil,
              "\(boundary.name.rawValue)：发出最终失能帧")
        boundary.handle(model)
        check(sent == 1, "\(boundary.name.rawValue)：已失能时重复触发不重复发帧")
    }
    // NSWorkspace 的三项再走真实通知路径（installLifecycleObservers 注册的观察者）。
    // 锁屏是分布式通知：测试不向全系统广播 com.apple.screenIsLocked（其它应用会跟着锁定）。
    for boundary in registered where !boundary.distributed {
        let model = makeGapActivePractice(clock: GapPracticeClock())
        var sent = 0
        model.synchronousDisableSenderForTest = { sent += 1 }
        model.installLifecycleObservers()
        NSWorkspace.shared.notificationCenter.post(name: boundary.name, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(!model.enabled && !model.practiceActive && !model.practiceTimerScheduledForTest,
              "\(boundary.name.rawValue)：通知到达后失能并中止 Practice")
        check(sent == 1 && !model.latestPublishedSnapshotEnabled && model.latestPublishedMatchTime == nil,
              "\(boundary.name.rawValue)：通知路径发出最终失能帧")
    }
}

/// HID：IOHIDManager 回调要在 common 模式下调度（菜单跟踪 / 拖动期间掉线也要当拍发现）；
/// 逻辑最小值表遇到重复 usage 不得 trap（修复前的构造方式直接崩：见 red/06-hidDuplicateUsageTrap.log）。
@MainActor
func nativeSafetyGapHIDGuardTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let hidLines = gapSource("Sources/MatchSticksDriverStaion/HIDInputManager.swift")
        .split(separator: "\n", omittingEmptySubsequences: false)
    let hidCode = hidLines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    check(hidCode.contains("CFRunLoopMode.commonModes.rawValue") && !hidCode.contains("CFRunLoopMode.defaultMode"),
          "HID：IOHIDManager 回调在 common 运行循环模式下调度")
    check(!hidCode.contains("uniqueKeysWithValues:"), "HID：逻辑最小值表不再用遇到重复键就崩溃的构造方式")
    // 重复 usage 的行为：取第一项，进程不崩（同描述符里 X 轴声明两次的设备）
    check(HIDInputManager.logicalMinimums(usages: [0x30, 0x31, 0x30], mins: [-128, 0, -1]) == [0x30: -128, 0x31: 0],
          "HID：重复 usage 取第一项的最小值")
    check(HIDInputManager.logicalMinimums(usages: [0x30, 0x35], mins: [0, -128]) == [0x30: 0, 0x35: -128],
          "HID：usage 不重复时与原表一致")
    check(HIDInputManager.logicalMinimums(usages: [], mins: []).isEmpty, "HID：没有轴时是空表")
}

/// 汇总入口（--safety-only 与全量运行各调一次）。
@MainActor
func nativeSafetyGapTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
                          requireOnScreenWindow: Bool = true) {
    nativeSafetyGapWireSlotTests(check)
    nativeSafetyGapRemoteEstopTests(check)
    nativeSafetyGapFirstEstopTests(check, requireOnScreenWindow: requireOnScreenWindow)
    nativeSafetyGapPracticeGateTests(check)
    nativeSafetyGapSessionBoundaryTests(check)
    nativeSafetyGapHIDGuardTests(check)
}
