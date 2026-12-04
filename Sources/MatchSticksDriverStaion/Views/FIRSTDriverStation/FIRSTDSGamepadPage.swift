import SwiftUI
import DSCore

/// FIRST Driver Station 的手柄页。
///
/// 布局照官方手柄页截图：顶部一排三个方块键（上移、下移、交换）和一个「Locked」开关；
/// 下面左边是手柄列表（选中项红头），右边是当前手柄的示意图。示意图里的每个元件都跟真实输入走：
/// 按下变绿，摇杆圆点跟位置，扳机条跟深度。示意图的具体画法是按截图复原的，尚未逐像素对照。
struct FIRSTDSGamepadPage: View {
    @Bindable var model: DSModel
    @State private var selectedIndex: Int?

    private var slots: [JoystickSlot] { model.joystickSlots }
    private var selected: JoystickSlot? {
        guard !slots.isEmpty else { return nil }
        if let selectedIndex, slots.indices.contains(selectedIndex) { return slots[selectedIndex] }
        return slots.first
    }
    private var selectedState: GamepadElementState? {
        selected.map { GamepadLayout.layout(for: model.gamepadSkin(for: $0)).state(for: GamepadSample(slot: $0)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 5) {
                moveButton("arrow.up", help: "Move Up") { model.moveSlot(selectedIndex ?? 0, up: true) }
                    .disabled(model.enabled || model.practiceActive || selectedIndex == nil || selectedIndex == 0)
                moveButton("arrow.down", help: "Move Down") { model.moveSlot(selectedIndex ?? 0, up: false) }
                    .disabled(model.enabled || model.practiceActive || selectedIndex == nil || selectedIndex! >= slots.count - 1)
                moveButton("arrow.left.arrow.right", help: "Swap") {}
                    .disabled(true)
                lockControl
            }
            HStack(alignment: .top, spacing: 5) {
                gamepadList
                FIRSTDSCard {
                    if let selected, let selectedState {
                        FIRSTDSGamepadDiagram(state: selectedState, name: selected.name)
                    } else {
                        Text("No gamepads")
                            .font(FIRSTDS.label())
                            .foregroundStyle(FIRSTDS.muted)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .padding(.horizontal, 5)
        .padding(.top, 7.5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: model.joystickSlots.map(\.uniqueID)) { _, ids in
            if let selectedIndex, !ids.indices.contains(selectedIndex) { self.selectedIndex = nil }
        }
    }

    private func moveButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(FIRSTDS.text)
                .frame(width: 27, height: 27)
                .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    /// 「Locked」：官方用来把手柄钉在固定槽位。我们的模型还没有这个功能，所以只画出样子并置灰。
    private var lockControl: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(FIRSTDS.text, lineWidth: 1.2)
                .frame(width: 18, height: 18)
            Text("Locked")
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.text)
            Spacer(minLength: 0)
        }
        .padding(.leading, 14)
        .frame(maxWidth: .infinity)
        .frame(height: 33, alignment: .leading)
        .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.cardRadius, style: .continuous))
        .opacity(0.5)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Not available")
    }

    private var gamepadList: some View {
        VStack(spacing: 0) {
            ForEach(Array(slots.enumerated()), id: \.element.uniqueID) { index, slot in
                Button { selectedIndex = index } label: {
                    Text("\(index) - \(slot.name)")
                        .font(FIRSTDS.label())
                        .foregroundStyle(FIRSTDS.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 3)
                        .frame(height: 18.5, alignment: .leading)
                        .background(isSelected(index) ? FIRSTDS.accent : FIRSTDS.card,
                                    in: RoundedRectangle(cornerRadius: isSelected(index) ? 7 : 0, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected(index) ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .frame(width: 136)
        .background(slots.isEmpty ? Color.clear : FIRSTDS.card, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func isSelected(_ index: Int) -> Bool {
        (selectedIndex ?? 0) == index
    }
}

/// 手柄示意图：白色线框 + 状态色。默认红，按下 / 有输入变绿；扳机竖条里的填充高度是按压深度。
/// 中间一行是最近按下的元件名、左右扳机深度条和 Back / Start 两个小方块。
struct FIRSTDSGamepadDiagram: View {
    let state: GamepadElementState
    let name: String

    private let idle = FIRSTDS.barOff
    private let active = FIRSTDS.barOn
    private let triggerBlue = Color(sRGBHex: 0x0000FF)

    var body: some View {
        GeometryReader { geo in
            // 设计稿 300×170，按可用空间等比缩放，靠左上放。
            let s = max(0.1, min(geo.size.width / 300, geo.size.height / 170))
            ZStack(alignment: .topLeading) {
                stick(center: CGPoint(x: 104, y: 120), radius: 27, scale: s, state: state.leftStick)
                stick(center: CGPoint(x: 298, y: 120), radius: 27, scale: s, state: state.rightStick)
                dpad(center: CGPoint(x: 57, y: 62), scale: s)
                faceButtons(center: CGPoint(x: 305, y: 58), scale: s)
                // 肩键：上部两侧的短竖条
                capsule(center: CGPoint(x: 131, y: 62), length: 26, scale: s,
                        fill: state.shoulderL ? active : idle, fraction: state.shoulderL ? 1 : 0)
                capsule(center: CGPoint(x: 228, y: 62), length: 26, scale: s,
                        fill: state.shoulderR ? active : idle, fraction: state.shoulderR ? 1 : 0)
                // 扳机：摇杆内侧的长竖条，填充高度 = 深度
                capsule(center: CGPoint(x: 133, y: 110), length: 30, scale: s, fill: idle,
                        fraction: triggerFraction(state.triggerL))
                capsule(center: CGPoint(x: 226, y: 110), length: 30, scale: s, fill: idle,
                        fraction: triggerFraction(state.triggerR))
                centerBlock
                    .frame(width: 84 * s)
                    .position(x: 179 * s, y: 92 * s)
                // 触控板（有这个键的手柄才有）
                if state.extras[.touchpad] != nil {
                    RoundedRectangle(cornerRadius: 2 * s, style: .continuous)
                        .strokeBorder(FIRSTDS.text, lineWidth: 1.6 * s)
                        .background(RoundedRectangle(cornerRadius: 2 * s, style: .continuous)
                            .fill(state.extras[.touchpad] == true ? active : .clear))
                        .frame(width: 58 * s, height: 20 * s)
                        .position(x: 36 * s, y: 136 * s)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .padding(.leading, 7)
        .padding(.top, 9)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
    }

    private var centerBlock: some View {
        VStack(spacing: 0) {
            Text(lastPressedName)
                .font(FIRSTDS.label(15))
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            depthBar(color: idle, fraction: triggerFraction(state.triggerL))
            depthBar(color: triggerBlue, fraction: triggerFraction(state.triggerR))
            HStack(spacing: 28) {
                square(on: state.back)
                square(on: state.start)
            }
            .padding(.top, 4)
        }
    }

    private func depthBar(color: Color, fraction: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Rectangle().fill(FIRSTDS.button)
            Rectangle().fill(color).frame(width: 58 * max(0, min(1, fraction)))
        }
        .frame(width: 58, height: 8)
        .padding(.top, 5)
    }

    private func square(on: Bool) -> some View {
        Rectangle().fill(on ? active : idle).frame(width: 9, height: 9)
    }

    /// 扳机深度 0…1；没有模拟量的扳机按「按下 = 1」。
    private func triggerFraction(_ trigger: GamepadTriggerState) -> CGFloat {
        if let depth = trigger.depth, depth.isFinite { return CGFloat(max(0, min(1, depth))) }
        return trigger.pressed ? 1 : 0
    }

    private var lastPressedName: String {
        for (face, pressed) in state.face.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where pressed {
            return "\(face.rawValue.capitalized)Face"
        }
        if let direction = state.dpad.sorted(by: { $0.rawValue < $1.rawValue }).first {
            return "DPad \(direction.rawValue.capitalized)"
        }
        if state.shoulderL { return "LeftBumper" }
        if state.shoulderR { return "RightBumper" }
        if state.triggerL.pressed { return "LeftTrigger" }
        if state.triggerR.pressed { return "RightTrigger" }
        if state.back { return "Back" }
        if state.start { return "Start" }
        if state.guide { return "Guide" }
        if state.leftStick.pressed { return "LeftStick" }
        if state.rightStick.pressed { return "RightStick" }
        if let extra = state.extras.sorted(by: { $0.key.rawValue < $1.key.rawValue }).first(where: \.value)?.key {
            return extra.rawValue.capitalized
        }
        return "—"
    }

    private func stick(center: CGPoint, radius: CGFloat, scale s: CGFloat, state stick: GamepadStickState) -> some View {
        ZStack {
            Circle().strokeBorder(FIRSTDS.text, lineWidth: 1.8 * s)
            Circle()
                .fill(stick.pressed || abs(stick.x) > 0.05 || abs(stick.yUp) > 0.05 ? active : idle)
                .frame(width: 6 * s, height: 6 * s)
                .offset(x: CGFloat(stick.x) * radius * s * 0.6, y: -CGFloat(stick.yUp) * radius * s * 0.6)
        }
        .frame(width: radius * 2 * s, height: radius * 2 * s)
        .position(x: center.x * s, y: center.y * s)
    }

    private func dpad(center: CGPoint, scale s: CGFloat) -> some View {
        let arm: CGFloat = 17, thickness: CGFloat = 11
        return ZStack {
            VStack(spacing: 0) {
                Rectangle().fill(state.dpad.contains(.up) ? active : idle).frame(width: thickness * s, height: arm * s)
                Rectangle().fill(state.dpad.contains(.down) ? active : idle).frame(width: thickness * s, height: arm * s)
            }
            HStack(spacing: 0) {
                Rectangle().fill(state.dpad.contains(.left) ? active : idle).frame(width: arm * s, height: thickness * s)
                Rectangle().fill(state.dpad.contains(.right) ? active : idle).frame(width: arm * s, height: thickness * s)
            }
        }
        .frame(width: (arm * 2 + thickness) * s, height: (arm * 2 + thickness) * s)
        .position(x: center.x * s, y: center.y * s)
    }

    private func faceButtons(center: CGPoint, scale s: CGFloat) -> some View {
        let r: CGFloat = 8, gap: CGFloat = 16
        func circle(_ on: Bool) -> some View {
            Circle().fill(on ? active : idle).frame(width: r * 2 * s, height: r * 2 * s)
        }
        return ZStack {
            circle(state.face[.north] == true).offset(y: -gap * s)
            circle(state.face[.east] == true).offset(x: gap * s)
            circle(state.face[.south] == true).offset(y: gap * s)
            circle(state.face[.west] == true).offset(x: -gap * s)
        }
        .frame(width: (gap * 2 + r * 2) * s, height: (gap * 2 + r * 2) * s)
        .position(x: center.x * s, y: center.y * s)
    }

    /// 竖条：白色描边，内部按 fraction 从下往上填 fill。
    private func capsule(center: CGPoint, length: CGFloat, scale s: CGFloat, fill: Color, fraction: CGFloat) -> some View {
        Capsule()
            .strokeBorder(FIRSTDS.text, lineWidth: 1.6 * s)
            .background(
                GeometryReader { inner in
                    VStack {
                        Spacer(minLength: 0)
                        fill.frame(height: max(0, inner.size.height - 3 * s) * max(0, min(1, fraction)))
                    }
                    .frame(width: inner.size.width - 3 * s)
                    .clipShape(Capsule())
                }
            )
        .frame(width: 6 * s, height: length * s)
        .position(x: center.x * s, y: center.y * s)
    }
}
