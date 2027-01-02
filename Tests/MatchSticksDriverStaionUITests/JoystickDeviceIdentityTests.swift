import Foundation
import DSCore

private func identityDevice(
    uniqueID: String,
    name: String,
    vendorID: Int,
    productID: Int,
    axes: [Float],
    buttons: UInt64,
    buttonCount: Int,
    povs: [Int16],
    isXbox: Bool,
    mode: GamepadInputMode,
    usbLocationID: UInt32?
) -> HIDDeviceSnapshot {
    HIDDeviceSnapshot(
        uniqueID: uniqueID, name: name, vendorID: vendorID, productID: productID,
        axes: axes, axisUsages: Array([0x30, 0x31, 0x32, 0x33, 0x34, 0x35].prefix(axes.count)),
        buttons: buttons, buttonCount: buttonCount, povs: povs, isXbox: isXbox,
        mode: mode,
        polarity: GamepadProfile.displayPolarity(
            vendorID: vendorID, productID: productID, name: name,
            xinputNormalized: mode == .xinput),
        usbLocationID: usbLocationID)
}

private func publishedInputMatches(_ actual: JoystickData, _ expected: HIDDeviceSnapshot) -> Bool {
    actual.axes == expected.axes && actual.buttons == expected.buttons && actual.povs == expected.povs
}

private func mrcDecodedInputMatches(_ actual: JoystickData, _ expected: HIDDeviceSnapshot) -> Bool {
    let axes = expected.axes.map { value -> Float in
        let raw = JoystickData.encodeAxis(value)
        return Float(raw) / (raw < 0 ? 128.0 : 127.0)
    }
    return actual.axes == axes && actual.buttons == expected.buttons && actual.povs == expected.povs
}

@MainActor
func joystickDeviceIdentityTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    let lone = identityDevice(
        uniqueID: "1234:5678:Generic HID", name: "Generic HID", vendorID: 0x1234, productID: 0x5678,
        axes: [-1, 0, 1], buttons: 0b101, buttonCount: 4, povs: [90], isXbox: false,
        mode: .directInput, usbLocationID: 0x00141000)
    let cold = DSModel()
    cold.hidPoller = { [lone, lone] }
    var scanFailures: [String] = []
    var sendFailures: [Int] = []
    for scan in 1...200 {
        cold.rescanJoysticks()
        cold.pollAndPublishSnapshot()
        if cold.joystickSlots.map(\.index) != [0] || cold.joystickSlots.map(\.uniqueID) != [lone.uniqueID] {
            scanFailures.append("\(scan): \(cold.joystickSlots.map(\.index))")
        }
        let data = cold.latestPublishedJoysticks
        let descriptors = cold.latestPublishedJoystickDescriptors
        if data.count != 6 || descriptors.count != 6
            || !publishedInputMatches(data[0], lone)
            || descriptors[0].name != lone.name || descriptors[0].index != 0 {
            sendFailures.append(scan)
        }
    }
    check(scanFailures.isEmpty,
          "相同 uniqueID 双快照连续重扫 200 次始终只有槽 0（失败扫描：\(scanFailures.prefix(6))）")
    check(sendFailures.isEmpty,
          "相同 uniqueID 双快照连续重扫 200 次机器人输入与描述符始终在槽 0（失败扫描：\(sendFailures.prefix(6))）")

    let other = identityDevice(
        uniqueID: "054c:0ce6:physical:dualsense-a", name: "DualSense Wireless Controller",
        vendorID: 0x054C, productID: 0x0CE6,
        axes: [1, 0, -1], buttons: 0b10, buttonCount: 15, povs: [180], isXbox: false,
        mode: .directInput, usbLocationID: 0x00142000)
    let manualID = GamepadDeviceCatalog.merged(hid: [lone], xinput: [])[0].uniqueID
    let manual = DSModel()
    var targetPresent = true
    manual.hidPoller = {
        GamepadDeviceCatalog.merged(hid: targetPresent ? [lone, lone, other] : [other], xinput: [])
    }
    manual.rescanJoysticks()
    let otherSeat = manual.joystickSlots.first(where: { $0.uniqueID == other.uniqueID })?.index ?? 0
    let loneSeat = manual.joystickSlots.first(where: { $0.uniqueID == manualID })?.index ?? 0
    manual.moveSlot(from: loneSeat, to: 4)
    check(manual.joystickSlots.first { $0.uniqueID == manualID }?.index == 4
          && manual.joystickSlots.first { $0.uniqueID == other.uniqueID }?.index == otherSeat
          && manual.joystickSlots.count == 2,
          "重复快照设备移到槽 4，另一只手柄保持原槽")
    var movedFailures: [Int] = []
    for scan in 1...200 {
        manual.rescanJoysticks()
        if manual.joystickSlots.first(where: { $0.uniqueID == manualID })?.index != 4
            || manual.joystickSlots.first(where: { $0.uniqueID == other.uniqueID })?.index != otherSeat
            || manual.joystickSlots.count != 2 {
            movedFailures.append(scan)
        }
    }
    check(movedFailures.isEmpty, "手动槽 4 后再重扫 200 次不回弹，其他手柄不动")
    targetPresent = false
    manual.rescanJoysticks()
    manual.pollAndPublishSnapshot()
    check(manual.joystickSlots.map(\.uniqueID) == [other.uniqueID]
          && manual.joystickSlots[0].index == otherSeat
          && manual.latestPublishedJoysticks[4] == JoystickData()
          && manual.latestPublishedJoystickDescriptors[4] == JoystickSlot.emptyDescriptor(index: 4),
          "槽 4 设备拔出后显式发送中性槽和空描述符，其他手柄保持原槽")
    targetPresent = true
    manual.rescanJoysticks()
    manual.pollAndPublishSnapshot()
    check(manual.joystickSlots.count == 2
          && manual.joystickSlots.first { $0.uniqueID == manualID }?.index == 4
          && manual.joystickSlots.first { $0.uniqueID == other.uniqueID }?.index == otherSeat
          && publishedInputMatches(manual.latestPublishedJoysticks[4], lone)
          && publishedInputMatches(manual.latestPublishedJoysticks[otherSeat], other)
          && manual.latestPublishedJoystickDescriptors[4].name == lone.name
          && manual.latestPublishedJoystickDescriptors[otherSeat].name == other.name,
          "槽 4 设备插回后恢复原槽，输入和描述符归属一致")

    let legacyID = "046d:c216:Logitech Dual Action"
    var first = identityDevice(
        uniqueID: legacyID, name: "Logitech Dual Action", vendorID: 0x046D, productID: 0xC216,
        axes: [-1, 0, 1, 0], buttons: 0b0011, buttonCount: 12, povs: [0], isXbox: false,
        mode: .directInput, usbLocationID: 0x00151000)
    var second = identityDevice(
        uniqueID: legacyID, name: "Logitech Dual Action", vendorID: 0x046D, productID: 0xC216,
        axes: [1, 0, -1, 0], buttons: 0b1100, buttonCount: 12, povs: [180], isXbox: false,
        mode: .directInput, usbLocationID: 0x00152000)
    let interfaces = GamepadDeviceCatalog.merged(hid: [first, first], xinput: [])
    check(interfaces.count == 1, "同物理手柄的多个 HID 接口在设备目录中只保留一个实例")
    var sparse = first
    sparse.axes = []
    sparse.axisUsages = []
    sparse.buttons = 0
    sparse.buttonCount = 0
    sparse.povs = []
    let sparseFirst = GamepadDeviceCatalog.merged(hid: [sparse, first], xinput: [])
    let richFirst = GamepadDeviceCatalog.merged(hid: [first, sparse], xinput: [])
    check(sparseFirst.count == 1 && sparseFirst[0].axes == first.axes
          && sparseFirst[0].buttons == first.buttons && sparseFirst[0].povs == first.povs
          && sparseFirst[0].buttonCount == first.buttonCount,
          "稀疏 HID 接口先枚举时仍保留完整驾驶控件")
    check(richFirst.count == 1 && richFirst[0].axes == first.axes
          && richFirst[0].buttons == first.buttons && richFirst[0].povs == first.povs
          && richFirst[0].buttonCount == first.buttonCount,
          "多接口报告源选择与枚举顺序无关")

    let pair = DSModel()
    pair.hidPoller = { GamepadDeviceCatalog.merged(hid: [first, second], xinput: []) }
    pair.rescanJoysticks()
    pair.pollAndPublishSnapshot()
    let initialCatalog = GamepadDeviceCatalog.merged(hid: [first, second], xinput: [])
    check(initialCatalog.count == 2 && Set(initialCatalog.map(\.uniqueID)).count == 2,
          "两只同型号同名称无序列号手柄按物理位置获得不同身份")
    check(pair.joystickSlots.count == 2 && Set(pair.joystickSlots.map(\.index)).count == 2,
          "两只同型号同名称无序列号手柄分别占槽")
    for device in [first, second] {
        guard let canonical = initialCatalog.first(where: { $0.usbLocationID == device.usbLocationID }),
              let slot = pair.joystickSlots.first(where: { $0.uniqueID == canonical.uniqueID }) else {
            check(false, "无序列号手柄可按物理位置找回槽位")
            continue
        }
        check(publishedInputMatches(pair.latestPublishedJoysticks[slot.index], device)
              && pair.latestPublishedJoystickDescriptors[slot.index].index == slot.index
              && pair.latestPublishedJoystickDescriptors[slot.index].buttonCount == device.buttonCount
              && pair.latestPublishedJoystickDescriptors[slot.index].povCount == device.povs.count,
              "无序列号手柄槽 \(slot.index) 的轴、按键、POV 与描述符属于同一物理设备")
    }
    first.axes = [1, 1, -1, 0]
    first.buttons = 0b0101
    first.povs = [90]
    second.axes = [-1, -1, 1, 0]
    second.buttons = 0b1010
    second.povs = [270]
    pair.pollAndPublishSnapshot()
    let updatedCatalog = GamepadDeviceCatalog.merged(hid: [first, second], xinput: [])
    for device in [first, second] {
        guard let canonical = updatedCatalog.first(where: { $0.usbLocationID == device.usbLocationID }),
              let slot = pair.joystickSlots.first(where: { $0.uniqueID == canonical.uniqueID }) else {
            check(false, "输入更新后无序列号手柄身份保持稳定")
            continue
        }
        check(publishedInputMatches(pair.latestPublishedJoysticks[slot.index], device),
              "输入更新后物理位置 \(String(device.usbLocationID ?? 0, radix: 16)) 不串台")
    }

    let matrix: [(label: String, skin: GamepadSkin, device: HIDDeviceSnapshot)] = [
        ("DualSense", .dualsense, identityDevice(
            uniqueID: "054c:0ce6:physical:ds5", name: "DualSense Wireless Controller",
            vendorID: 0x054C, productID: 0x0CE6, axes: [-1, 0, 1, 0, -1, 1],
            buttons: 0b101, buttonCount: 15, povs: [0], isXbox: false, mode: .directInput,
            usbLocationID: 0x00201000)),
        ("DualShock 4", .dualshock4, identityDevice(
            uniqueID: "054c:09cc:physical:ds4", name: "Wireless Controller",
            vendorID: 0x054C, productID: 0x09CC, axes: [1, 0, -1, 0, 1, -1],
            buttons: 0b110, buttonCount: 14, povs: [45], isXbox: false, mode: .directInput,
            usbLocationID: 0x00202000)),
        ("Xbox Series", .xboxSeries, identityDevice(
            uniqueID: "045e:0b12:physical:xbox", name: "Xbox Wireless Controller",
            vendorID: 0x045E, productID: 0x0B12, axes: [-1, 1, 0, 1, 0, -1],
            buttons: 0b1001, buttonCount: 11, povs: [90], isXbox: true, mode: .xinput,
            usbLocationID: 0x00203000)),
        ("飞智冰原狼 4", .direwolf4, identityDevice(
            uniqueID: "045e:028e:physical:direwolf", name: "Flydigi Direwolf 4",
            vendorID: 0x045E, productID: 0x028E, axes: [1, -1, 0, -1, 0, 1],
            buttons: 0b1010, buttonCount: 15, povs: [], isXbox: true, mode: .xinput,
            usbLocationID: 0x00204000)),
        ("F310 D", .f310, identityDevice(
            uniqueID: "046d:c216:usb:00100000", name: "Logitech Dual Action",
            vendorID: 0x046D, productID: 0xC216, axes: [-1, 0, 1, 0],
            buttons: 0b0110, buttonCount: 12, povs: [135], isXbox: false, mode: .directInput,
            usbLocationID: 0x00100000)),
        ("F310 X", .f310, identityDevice(
            uniqueID: "046d:c21d:xinputusb:00110000", name: "Gamepad F310",
            vendorID: 0x046D, productID: 0xC21D, axes: [0, 1, -1, 1, 0, -1],
            buttons: 0b10001, buttonCount: 11, povs: [225], isXbox: true, mode: .xinput,
            usbLocationID: 0x00110000)),
        ("Extreme 3D Pro", .extreme3DPro, identityDevice(
            uniqueID: "046d:c215:usb:00120000", name: "Logitech Extreme 3D Pro",
            vendorID: 0x046D, productID: 0xC215, axes: [1, -1, 0, 1],
            buttons: 0b100001, buttonCount: 12, povs: [315], isXbox: false, mode: .directInput,
            usbLocationID: 0x00120000)),
        ("通用 HID", .generic, identityDevice(
            uniqueID: "1234:5678:usb:00130000", name: "Generic HID",
            vendorID: 0x1234, productID: 0x5678, axes: [-1, 0, 1],
            buttons: 0b0011, buttonCount: 4, povs: [270], isXbox: false, mode: .directInput,
            usbLocationID: 0x00130000)),
    ]
    for item in matrix {
        let device = item.device
        check(GamepadProfile.detect(vendorID: device.vendorID, productID: device.productID, name: device.name) == item.skin,
              "\(item.label) 模拟设备型号识别正确")
        let model = DSModel()
        model.hidPoller = { [device, device] }
        for _ in 0..<3 { model.rescanJoysticks() }
        model.pollAndPublishSnapshot()
        check(model.joystickSlots.map(\.index) == [0]
              && publishedInputMatches(model.latestPublishedJoysticks[0], device),
              "\(item.label) 重复接口重扫后仍只有槽 0 且输入一致")
        model.moveSlot(from: 0, to: 4)
        model.pollAndPublishSnapshot()
        let data = model.latestPublishedJoysticks
        let descriptors = model.latestPublishedJoystickDescriptors
        check(model.joystickSlots.map(\.index) == [4]
              && data.count == 6 && descriptors.count == 6
              && publishedInputMatches(data[4], device)
              && data.enumerated().allSatisfy { $0.offset == 4 || $0.element == JoystickData() }
              && descriptors[4].index == 4 && descriptors[4].name == device.name
              && descriptors[4].isXbox == device.isXbox
              && descriptors[4].type == (device.isXbox ? 1 : 20)
              && descriptors[4].buttonCount == device.buttonCount
              && descriptors[4].povCount == device.povs.count,
              "\(item.label) 槽 4 的界面、发送输入和设备描述符一致，其余槽为空")
        let wireDescriptors = decodeDescriptorTag(NICodec.joystickDescriptorTag(descriptors))
        check(wireDescriptors.count == 6 && wireDescriptors[4].index == 4
              && wireDescriptors[4].name == device.name
              && wireDescriptors[4].isXbox == device.isXbox
              && wireDescriptors[4].type == (device.isXbox ? 1 : 20)
              && wireDescriptors[4].buttonCount == device.buttonCount
              && wireDescriptors[4].povCount == device.povs.count,
              "\(item.label) 机器人收到的 NI 描述符与槽 4 物理设备一致")
        let ni = NICodec.decodeControl(NICodec.controlPacket(
            seq: 1, control: ControlWord(), request: RequestWord(), alliance: .red1, joysticks: data))
        check(ni?.joysticks.count == 6 && publishedInputMatches(ni!.joysticks[4], device),
              "\(item.label) NI 控制包轴、按键、POV 来自槽 4 同一设备")
        let mrc = MRCPackets.decodeControl(MRCPackets.controlPacket(
            seq: 1, control: MRCControlWord(), alliance: .red1, joysticks: data))
        check(mrc?.joysticks.count == 6 && mrcDecodedInputMatches(mrc!.joysticks[4], device),
              "\(item.label) MRC 控制包轴、按键、POV 来自槽 4 同一设备")
    }

    // #709：JoystickSlot.apply(_:) 必须同步更新 buttonCount 与 isXbox，并保持缓存描述符一致
    let initialDev = identityDevice(
        uniqueID: "9999:0001:evolving", name: "Evolving Pad", vendorID: 0x1234, productID: 0x0001,
        axes: [0.0, 0.0], buttons: 0b0001, buttonCount: 4, povs: [], isXbox: false,
        mode: .directInput, usbLocationID: 0x00300000
    )
    var evolvingSlot = JoystickSlot(index: 2, device: initialDev)
    check(evolvingSlot.buttonCount == 4 && !evolvingSlot.isXbox
          && evolvingSlot.descriptor.buttonCount == 4
          && !evolvingSlot.descriptor.isXbox && evolvingSlot.descriptor.type == 20,
          "#709 初始槽位与缓存描述符匹配 4 键非 Xbox")
    let richerDev = identityDevice(
        uniqueID: "9999:0001:evolving", name: "Evolving Pad Pro", vendorID: 0x1234, productID: 0x0001,
        axes: [0.25, -0.5, 0.75], buttons: (1 << 13) | 1, buttonCount: 14, povs: [90], isXbox: true,
        mode: .xinput, usbLocationID: 0x00300000
    )
    evolvingSlot.apply(richerDev)
    check(evolvingSlot.buttonCount == 14 && evolvingSlot.isXbox,
          "#709 JoystickSlot.apply 同步更新 buttonCount=14 与 isXbox=true")
    check(evolvingSlot.descriptor.index == 2
          && evolvingSlot.descriptor.name == "Evolving Pad Pro"
          && evolvingSlot.descriptor.buttonCount == 14
          && evolvingSlot.descriptor.isXbox
          && evolvingSlot.descriptor.type == 1
          && evolvingSlot.descriptor.axisTypes.count == 3
          && evolvingSlot.descriptor.povCount == 1,
          "#709 JoystickSlot 缓存描述符在 apply 后保持完全同步")
    evolvingSlot.index = 5
    check(evolvingSlot.descriptor.index == 5, "#709 JoystickSlot 修改 index 后缓存描述符同步更新")

    // #709：HIDInputManager 预计算模拟扳机轴索引与 normalizingAnalogTriggers 语义一致
    let dsIndices = HIDInputManager.analogTriggerIndices(
        vendorID: 0x054C, productID: 0x0CE6, name: "DualSense Wireless Controller", mode: .directInput,
        emittedUsages: [0x30, 0x31, 0x32, 0x35, 0x33, 0x34],
        logicalMinimums: [0x30: 0, 0x31: 0, 0x32: 0, 0x35: 0, 0x33: 0, 0x34: 0]
    )
    check(dsIndices == [4, 5], "#709 DualSense 预计算模拟扳机索引为 [4, 5]（实得 \(String(describing: dsIndices))）")
    let xinputIndices = HIDInputManager.analogTriggerIndices(
        vendorID: 0x045E, productID: 0x028E, name: "Xbox Controller", mode: .xinput,
        emittedUsages: [0x30, 0x31, 0x32, 0x35, 0x33, 0x34],
        logicalMinimums: [0x30: -32768, 0x31: -32768, 0x32: 0, 0x35: 0, 0x33: -32768, 0x34: -32768]
    )
    check(xinputIndices == [2, 3], "#709 XInput 预计算模拟扳机索引为 [2, 3]（实得 \(String(describing: xinputIndices))）")
    let signedTriggerIndices = HIDInputManager.analogTriggerIndices(
        vendorID: 0x045E, productID: 0x028E, name: "Xbox Controller", mode: .xinput,
        emittedUsages: [0x30, 0x31, 0x32, 0x35, 0x33, 0x34],
        logicalMinimums: [0x32: -128, 0x35: -128]
    )
    check(signedTriggerIndices == nil, "#709 有符号逻辑最小值的扳机不误判为 0..1 归一化")
}
