import SwiftUI
import DSCore

/// 左栏的 Gamepads 页。
///
/// 版式照官方 alpha-8：顶部 ↑ ↓ 和改名三个方块键，下面左右两列——左列是手柄清单（120 宽），
/// 右列是当前手柄的详情，两列各有一条 40 高的标题条和一块 145 高的卡片。官方没有接了手柄时的截图，
/// 详情区里的内容（名字、Locked、Axes / Buttons / POVs）是按官方文案和真实输入自己排的。
struct FIRSTDSGamepadPage: View {
    @Bindable var model: DSModel
    @State private var selectedID: String?
    @State private var section: Section = .axes

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }
    private let listWidth: CGFloat = 120
    /// 清单卡右缘 165 到详情卡左缘 174 的间隔。
    private let columnGap: CGFloat = 9
    private let columnHeaderHeight: CGFloat = 40
    private let columnBodyHeight: CGFloat = 145

    enum Section: String, CaseIterable {
        case axes = "Axes", buttons = "Buttons", povs = "POVs"
    }

    private var slots: [JoystickSlot] { model.joystickSlots }
    private var detailWidth: CGFloat { L.pagesWidth - listWidth - columnGap }

    private var selected: JoystickSlot? {
        slots.first { $0.uniqueID == selectedID } ?? slots.first
    }
    private var selectedState: GamepadElementState? {
        selected.map { GamepadLayout.layout(for: model.gamepadSkin(for: $0), mode: $0.mode).state(for: GamepadSample(slot: $0)) }
    }
    private var controlsLocked: Bool { model.enabled || model.practiceActive || model.aiControlLocked }

    var body: some View {
        // 两列各占一块固定区域：左列 120（按钮行 + 清单卡 (45, 50)），右列 261（标题卡 + 详情卡 (174, 5)）。
        // firstDSFrame 靠 position 定位，只能放在 ZStack 里；直接放进 HStack / VStack 会把那一格撑成可伸缩的。
        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                gamepadList
                // 官方的三个方块：46、85、126，各 39×40。
                HStack(spacing: 0) {
                    FIRSTDSSquareButton(icon: .moveUp, size: L.gamepadButtonSize,
                                        disabled: controlsLocked || (selected?.index ?? 0) <= 0,
                                        help: "Move Up") {
                        moveSelection(up: true)
                    }
                    FIRSTDSSquareButton(icon: .moveDown, size: L.gamepadButtonSize,
                                        disabled: controlsLocked || selected == nil || (selected?.index ?? 0) >= max(5, slots.last?.index ?? 0),
                                        help: "Move Down") {
                        moveSelection(up: false)
                    }
                    FIRSTDSSquareButton(icon: .rename, size: L.gamepadButtonSize,
                                        disabled: true, help: "Rename Gamepad") {}
                        .padding(.leading, 2)
                }
                .firstDSFrame(CGRect(x: 1, y: 0, width: L.gamepadButtonSize.width * 3 + 2,
                                     height: L.gamepadButtonSize.height))
            }

            VStack(spacing: 5) {
                FIRSTDSCard {
                    Group {
                        if let selected {
                            detailHeader(selected)
                        }
                    }
                    .frame(width: detailWidth, height: columnHeaderHeight, alignment: .leading)
                }
                FIRSTDSCard {
                    Group {
                        if let selectedState {
                            detailBody(selectedState)
                        }
                    }
                    .frame(width: detailWidth, height: columnBodyHeight, alignment: .topLeading)
                }
            }
            .firstDSFrame(CGRect(x: listWidth + columnGap, y: 0, width: detailWidth, height: L.pagesHeight))
        }
        .frame(width: L.pagesWidth, height: L.pagesHeight, alignment: .topLeading)
        .onChange(of: model.joystickSlots.map(\.uniqueID)) { _, ids in
            if let selectedID, !ids.contains(selectedID) { self.selectedID = nil }
        }
    }

    // MARK: 清单

    private var gamepadList: some View {
        FIRSTDSCard {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(slots, id: \.uniqueID) { slot in
                    let isSelected = selected?.uniqueID == slot.uniqueID
                    Button { selectedID = slot.uniqueID } label: {
                        Text("\(slot.index) - \(slot.name)")
                            .font(FIRSTDS.label())
                            .foregroundStyle(FIRSTDS.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 5)
                            .firstDSSize(CGSize(width: listWidth, height: 20))
                            .background(isSelected ? FIRSTDS.accent : .clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
        }
        .firstDSFrame(CGRect(x: 0, y: columnHeaderHeight + 5, width: listWidth, height: columnBodyHeight))
    }

    private func moveSelection(up: Bool) {
        guard let selected else { return }
        selectedID = selected.uniqueID
        model.moveSlot(selected.index, up: up)
    }

    // MARK: 详情

    /// 标题条：手柄名加 Locked 开关。Locked 用来把手柄钉在固定槽位，本应用没有这个功能，开关只画出样子。
    private func detailHeader(_ slot: JoystickSlot) -> some View {
        HStack(spacing: 10) {
            Text(slot.name)
                .font(FIRSTDS.label(FIRSTDS.titleSize, weight: .bold))
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            FIRSTDSToggle(isOn: .constant(false), enabled: false)
            Text("Locked")
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.muted)
        }
        .padding(.horizontal, 8)
        .help("Not available")
    }

    private func detailBody(_ state: GamepadElementState) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 14) {
                ForEach(Section.allCases, id: \.self) { item in
                    Button { section = item } label: {
                        Text(item.rawValue)
                            .font(FIRSTDS.label(weight: section == item ? .bold : .regular))
                            .foregroundStyle(section == item ? FIRSTDS.text : FIRSTDS.muted)
                            .frame(maxWidth: .infinity)
                            .frame(height: 20)
                            .background(section == item ? FIRSTDS.button : .clear,
                                        in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(section == item ? .isSelected : [])
                }
            }
            switch section {
            case .axes: axes(state)
            case .buttons: buttons(state)
            case .povs: povs(state)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    struct AxisRow: Equatable {
        let name: String
        /// -1…1；扳机是 0…1。
        let value: Float
        let bipolar: Bool
    }

    static let axisFontSize: CGFloat = 11
    static let axisLabelWidth: CGFloat = 72
    static let axisBarWidth: CGFloat = 120
    static let axisValueWidth: CGFloat = 40
    static let axisRowHeight: CGFloat = 15
    static let axisRowSpacing: CGFloat = 3

    private func axes(_ state: GamepadElementState) -> some View {
        VStack(alignment: .leading, spacing: Self.axisRowSpacing) {
            ForEach(Array(Self.axisRows(state).enumerated()), id: \.offset) { _, row in
                // 摇杆从中间往两边长，扳机从左往右长。
                let magnitude = CGFloat(max(0, min(1, abs(row.value))))
                let halfBar = Self.axisBarWidth / 2
                let fillWidth = max(2, magnitude * (row.bipolar ? halfBar : Self.axisBarWidth))
                let leading = row.bipolar ? (row.value < 0 ? halfBar - fillWidth : halfBar) : 0
                HStack(spacing: 6) {
                    Text(row.name)
                        .font(FIRSTDS.mono(Self.axisFontSize))
                        .foregroundStyle(FIRSTDS.text)
                        .lineLimit(1)
                        .frame(width: Self.axisLabelWidth, alignment: .leading)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color(sRGBHex: 0x1A1A1A)).frame(height: 8)
                        Capsule().fill(FIRSTDS.barOn).frame(width: fillWidth, height: 8).offset(x: leading)
                    }
                    .frame(width: Self.axisBarWidth, height: 8)
                    Text(String(format: "% .2f", row.value))
                        .font(FIRSTDS.mono(Self.axisFontSize))
                        .foregroundStyle(FIRSTDS.muted)
                        .lineLimit(1)
                        .frame(width: Self.axisValueWidth, alignment: .trailing)
                }
                .frame(height: Self.axisRowHeight)
            }
        }
    }

    static func axisRows(_ state: GamepadElementState) -> [AxisRow] {
        func depth(_ trigger: GamepadTriggerState) -> Float {
            trigger.depth.map { max(0, min(1, $0)) } ?? (trigger.pressed ? 1 : 0)
        }
        return [
            AxisRow(name: "L Stick X", value: state.leftStick.x, bipolar: true),
            AxisRow(name: "L Stick Y", value: state.leftStick.yUp, bipolar: true),
            AxisRow(name: "R Stick X", value: state.rightStick.x, bipolar: true),
            AxisRow(name: "R Stick Y", value: state.rightStick.yUp, bipolar: true),
            AxisRow(name: "L Trigger", value: depth(state.triggerL), bipolar: false),
            AxisRow(name: "R Trigger", value: depth(state.triggerR), bipolar: false),
        ]
    }

    /// 元件名用官方文案；按下的亮绿，没按的是深灰。
    private func buttons(_ state: GamepadElementState) -> some View {
        var items = [
            ("Face Up", state.face[.north] == true), ("Face Right", state.face[.east] == true),
            ("Face Down", state.face[.south] == true), ("Face Left", state.face[.west] == true),
            ("Left Bumper", state.shoulderL), ("Right Bumper", state.shoulderR),
            ("Left Trigger", state.triggerL.pressed), ("Right Trigger", state.triggerR.pressed),
            ("Misc 1", state.back), ("Start", state.start), ("Guide", state.guide),
            ("Touchpad", state.extras[.touchpad] == true), ("Misc 2", state.extras[.share] == true),
            ("Left Paddle 1", state.extras[.backL] == true), ("Right Paddle 1", state.extras[.backR] == true),
        ]
        if let microphone = state.extras[.microphone] { items.append(("Mic Mute", microphone)) }
        return ScrollView { chipGrid(items) }
    }

    private func povs(_ state: GamepadElementState) -> some View {
        chipGrid(GamepadDirection.allCases.map { ("DPad \($0.rawValue.capitalized)", state.dpad.contains($0)) })
    }

    private func chipGrid(_ items: [(name: String, on: Bool)]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 5)], alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Text(item.name)
                    .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                    .foregroundStyle(FIRSTDS.text)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    .background(item.on ? FIRSTDS.barOn : Color(sRGBHex: 0x1A1A1A),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
        }
    }
}
