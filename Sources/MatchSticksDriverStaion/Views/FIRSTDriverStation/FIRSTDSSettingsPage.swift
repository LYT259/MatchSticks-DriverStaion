import SwiftUI
import AppKit
import DSCore

/// FIRST Driver Station 的设置页。
///
/// 官方设置页的条目名取自程序里的文案表（Settings_* 键）；这一页没有官方截图可对照，
/// 版式是按主界面的卡片风格排的，尚未逐像素核对。只收录我们应用里真实存在的设置，
/// 每一项都直接绑定模型、即时生效。
struct FIRSTDSSettingsPage: View {
    @Bindable var model: DSModel
    @State private var teamText = ""
    @State private var confirmReboot = false
    @State private var confirmRestart = false

    private var connectionLocked: Bool { model.uiConnectionEditingLocked || model.commConnected }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                section("Robot") {
                    row("Team Number") {
                        TextField("—", text: $teamText)
                            .textFieldStyle(.plain)
                            .font(FIRSTDS.mono())
                            .foregroundStyle(FIRSTDS.text)
                            .onSubmit { applyTeam() }
                            .frame(width: 110, height: 26, alignment: .leading)
                            .padding(.horizontal, 9)
                            .background(FIRSTDS.field, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous)
                                .strokeBorder(FIRSTDS.fieldBorder, lineWidth: 1))
                            .disabled(connectionLocked)
                            .accessibilityLabel("Team Number")
                    }
                    row("Reboot Robot") {
                        actionButton("Reboot Robot", disabled: !model.commConnected || model.enabled || model.practiceActive) { confirmReboot = true }
                    }
                    row("Restart Robot Code") {
                        actionButton("Restart Robot Code", disabled: !model.commConnected || model.enabled || model.practiceActive) { confirmRestart = true }
                    }
                }
                section("Match Info") {
                    row("Event Name") {
                        textField("Optional", text: $model.competition)
                    }
                    row("Match Type") {
                        FIRSTDSPicker(
                            title: "Match Type",
                            id: \.self,
                            selection: Binding(get: { MatchTypeOption(model.matchType) },
                                               set: { model.matchType = UInt8($0?.rawValue ?? 0) }),
                            options: MatchTypeOption.allCases,
                            label: { $0.title }, color: { _ in FIRSTDS.text },
                            size: CGSize(width: 160, height: 26)
                        )
                    }
                    row("Game Data") {
                        textField("Optional", text: $model.gameData)
                    }
                }
                section("Match Timing") {
                    stepper("Start Delay", value: $model.practiceStartDelay, range: 0...30, step: 1, unit: "s")
                    stepper("Auto Time", value: $model.practiceAutoTime, range: 0...60, step: 1, unit: "s")
                    stepper("Tele Delay", value: $model.practiceDelayTime, range: 0...60, step: 1, unit: "s")
                    stepper("Tele Time", value: $model.practiceTeleopTime, range: 0...300, step: 1, unit: "s")
                    row("Reset Times") {
                        actionButton(tr("应用官方时序")) { model.applyPracticeTimingPreset() }
                    }
                }
                section("Sound") {
                    row("Play Phase Sounds") { checkBox(isOn: $model.soundsEnabled) }
                    row("Play Enable / Disable Sounds") { checkBox(isOn: $model.enableDisableSoundsEnabled) }
                }
                section("Webpage") {
                    row("Webpage Available At") {
                        Button {
                            if let url = URL(string: "http://localhost:6768") { NSWorkspace.shared.open(url) }
                        } label: {
                            Text("http://localhost:6768")
                                .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                                .foregroundStyle(FIRSTDS.text)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .help("Open Webpage")
                    }
                }
            }
            .padding(.horizontal, 5)
            .padding(.top, 7.5)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { teamText = model.teamNumber > 0 ? String(model.teamNumber) : "" }
        .onChange(of: model.teamNumber) { _, value in if teamText != String(value) { teamText = value > 0 ? String(value) : "" } }
        .confirmationDialog(tr("确认重启机器人控制器？"), isPresented: $confirmReboot, titleVisibility: .visible) {
            Button(tr("重启控制器"), role: .destructive) { model.rebootRoboRIO() }
        } message: {
            Text(tr("机器人将暂时断开连接。请确认当前已失能。"))
        }
        .confirmationDialog(tr("确认重启机器人程序？"), isPresented: $confirmRestart, titleVisibility: .visible) {
            Button(tr("重启程序"), role: .destructive) { model.restartRobotCode() }
        } message: {
            Text(tr("重启会中断当前程序。请先确认机器人已失能。"))
        }
    }

    private enum MatchTypeOption: Int, CaseIterable {
        case unspecified = 0, practice = 1, qualification = 2, playoff = 3
        init(_ raw: UInt8) { self = MatchTypeOption(rawValue: Int(raw)) ?? .unspecified }
        var title: String {
            switch self {
            case .unspecified: return "Unspecified"
            case .practice: return "Practice"
            case .qualification: return "Qualification"
            case .playoff: return "Playoff"
            }
        }
    }

    private func applyTeam() {
        guard let team = Int(teamText.trimmingCharacters(in: .whitespaces)), team >= 0, !connectionLocked else {
            teamText = model.teamNumber > 0 ? String(model.teamNumber) : ""
            return
        }
        model.teamNumber = team
    }

    // MARK: 版式

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FIRSTDS.card, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.cardRadius, style: .continuous))
        .overlay(alignment: .topLeading) {
            Text(title)
                .font(FIRSTDS.label(FIRSTDS.smallMonoSize))
                .foregroundStyle(FIRSTDS.muted)
                .padding(.leading, 10)
                .offset(y: -10)
        }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.text)
                .frame(width: 200, alignment: .leading)
            control()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func textField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(FIRSTDS.mono())
            .foregroundStyle(FIRSTDS.text)
            .frame(width: 200, height: 26, alignment: .leading)
            .padding(.horizontal, 9)
            .background(FIRSTDS.field, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: FIRSTDS.Layout.fieldRadius, style: .continuous)
                .strokeBorder(FIRSTDS.fieldBorder, lineWidth: 1))
    }

    private func actionButton(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(height: 26)
                .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
    }

    private func checkBox(isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(FIRSTDS.text, lineWidth: 1.2)
                if isOn.wrappedValue {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(FIRSTDS.barOn)
                        .padding(2)
                }
            }
            .frame(width: 18, height: 18)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private func stepper(_ title: String, value: Binding<TimeInterval>, range: ClosedRange<Double>, step: Double, unit: String) -> some View {
        row(title) {
            HStack(spacing: 0) {
                stepperArrow("minus") { value.wrappedValue = max(range.lowerBound, (value.wrappedValue - step).rounded()) }
                Text("\(Int(value.wrappedValue.rounded())) \(unit)")
                    .font(FIRSTDS.mono())
                    .foregroundStyle(FIRSTDS.text)
                    .monospacedDigit()
                    .frame(width: 62)
                stepperArrow("plus") { value.wrappedValue = min(range.upperBound, (value.wrappedValue + step).rounded()) }
            }
        }
    }

    private func stepperArrow(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(FIRSTDS.text)
                .frame(width: 24, height: 24)
                .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
