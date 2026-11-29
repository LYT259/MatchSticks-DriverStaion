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
            $0?.searchableText ?? "自动识别 自动检测 Auto Detect"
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
    check(search("冰原狼") == [.direwolf4], "冰原狼搜索只保留四代")
    check(search("Direwolf 4") == [.direwolf4], "英文型号与代数可组合搜索")
    check(search("Direwolf 2").isEmpty, "已移除的冰原狼旧型号不再出现")
    check(search("Logitech").contains(.f310) && search("Logitech").contains(.extreme3DPro),
          "罗技英文名可找到 F310 与飞行摇杆")
    check(search("不存在的型号").isEmpty, "无结果查询返回空列表")
    check(search("自动检测") == [nil], "自动项可通过其中文别名找到")
}

/// 2026-11-29 用户报告：USB 页槽位卡自动识别为 PS4，在「手柄造型」下拉里手动改成 Xbox 后图片不变，
/// 要动一下摇杆或按一个键才换图。修复前改覆盖只写设置、没有可观察状态变化，读取造型的视图
/// 直到轴/按键数值变化才顺带重画。
@MainActor
func gamepadSkinOverrideRefreshTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    final class OnePS4Feed {
        var devices: [HIDDeviceSnapshot] {
            [HIDDeviceSnapshot(uniqueID: "ps4-skin-refresh:s", name: "Wireless Controller",
                              vendorID: 0x054C, productID: 0x05C4,
                              axes: [0], axisUsages: [0x30], buttons: 0, buttonCount: 14, povs: [-1],
                              isXbox: false, mode: .directInput,
                              polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false),
                              usbLocationID: nil)]
        }
    }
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
    func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func sceneViews(in view: NSView) -> [ThumbstickSceneView] {
        descendants(view).compactMap { $0 as? ThumbstickSceneView }
    }
    /// 三维摇杆场景的机身贴图宽度 = 该造型原图宽度（PS4 967、Xbox 1023）。
    func bodyImageWidth(_ scene: SCNScene?) -> Int? {
        guard let contents = scene?.rootNode.childNode(withName: "body", recursively: false)?
            .geometry?.materials.first?.diffuse.contents,
            CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
        return (contents as! CGImage).width
    }

    let model = DSModel()
    let feed = OnePS4Feed()
    model.hidPoller = { feed.devices }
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
    window.orderFront(nil)
    defer { window.orderOut(nil); window.close() }
    host.layoutSubtreeIfNeeded()
    host.display()
    settle()
    let ps4Width = Int(GamepadArtworkCatalog.spec(for: .dualshock4).referenceSize.width)
    let xboxWidth = Int(GamepadArtworkCatalog.spec(for: .xboxSeries).referenceSize.width)
    let initialScenes = sceneViews(in: host).map(\.scene)
    check(probe.skin == .dualshock4 && initialScenes.count == 2 &&
          initialScenes.allSatisfy { bodyImageWidth($0) == ps4Width },
          "托管的手柄造型首帧画出 PS4 图片")

    // 改型号：不重新发布槽位，也没有任何轴/按键输入。
    let evaluationsBefore = probe.evaluations
    model.setGamepadSkinOverride(.xboxSeries, for: slot)
    settle()
    let xboxScenes = sceneViews(in: host).map(\.scene)
    check(probe.evaluations > evaluationsBefore, "改型号后读取造型的视图立即重画，不等待轴/按键变化")
    check(probe.skin == .xboxSeries && xboxScenes.count == 2 &&
          xboxScenes.allSatisfy { bodyImageWidth($0) == xboxWidth },
          "重画后的三维摇杆场景换成 Xbox 图片")

    let evaluationsXbox = probe.evaluations
    model.setGamepadSkinOverride(nil, for: slot)
    settle()
    let autoScenes = sceneViews(in: host).map(\.scene)
    check(probe.evaluations > evaluationsXbox && probe.skin == .dualshock4 &&
          autoScenes.allSatisfy { bodyImageWidth($0) == ps4Width },
          "改回自动识别后立即恢复 PS4 图片")
}
