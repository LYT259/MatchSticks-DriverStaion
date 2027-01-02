import SwiftUI
import AppKit
import DSCore

/// 左栏的 Settings 页。
///
/// 条目、顺序和坐标照官方 alpha-8 设置页的控件坐标表（内容高 1107，视口 374×190，右侧滚动条）。
/// 每一项都直接绑定模型、即时生效；官方有而本应用没有的设置（窗口模式以外的两种、Team Number Required
/// 这类 SystemCore / MRC 专用的开关、Stop Robot Code 等）按原样画出但不可用，提示里说明原因。
struct FIRSTDSSettingsPage: View {
    @Bindable var model: DSModel
    @State private var teamText: String
    @FocusState private var teamFieldFocused: Bool
    @State private var confirmReboot = false
    @State private var confirmRestart = false
    @State private var showShortcuts = false
    @State private var showAbout = false
    // 比赛信息先改本地草稿，点 Apply Match Info 才写进模型（同官方）。
    @State private var eventDraft = ""
    @State private var matchTypeDraft: UInt8 = 0
    @State private var timeDrafts: [String] = ["", "", "", ""]

    init(model: DSModel) {
        self.model = model
        _teamText = State(initialValue: Self.formattedTeamNumber(model.teamNumber))
    }

    static func formattedTeamNumber(_ teamNumber: Int) -> String {
        teamNumber > 0 ? String(teamNumber) : ""
    }

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }
    private let fieldHeight: CGFloat = 32
    private let labelHeight: CGFloat = 22
    private let rowHeight: CGFloat = 32

    /// 比赛类型的内部值与官方写法：下标 1 Practice、2 Qualification、3 Playoff。
    private static let matchTypeNames = ["", "Practice", "Qualification", "Playoff"]

    private var connectionLocked: Bool { model.uiConnectionEditingLocked }
    private var unavailable: String { tr("本应用暂不支持这项设置") }
    private var contentHeight: CGFloat { 1107 }

    var body: some View {
        // 右侧 16 宽是常驻的滚动条槽；内容在左边的 374 宽里滚动，真实系统滚动条显示在右侧槽内。
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color(sRGBHex: 0x1E1E1E))
                .firstDSFrame(CGRect(x: L.settingsViewportWidth, y: 0, width: L.pagesWidth - L.settingsViewportWidth,
                                     height: L.pagesHeight))
            ScrollView(.vertical, showsIndicators: true) {
                content
                    .firstDSFrame(CGRect(x: 0, y: 0, width: L.settingsViewportWidth, height: contentHeight))
                    .frame(width: L.pagesWidth, height: contentHeight, alignment: .topLeading)
            }
            .scrollIndicators(.visible, axes: .vertical)
            .firstDSFrame(CGRect(x: 0, y: 0, width: L.pagesWidth, height: L.pagesHeight))
        }
        .frame(width: L.pagesWidth, height: L.pagesHeight, alignment: .topLeading)
        .onAppear { loadDrafts() }
        .onChange(of: model.teamNumber) { _, value in
            let formatted = Self.formattedTeamNumber(value)
            if teamText != formatted { teamText = formatted }
        }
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
        .sheet(isPresented: $showShortcuts) { FIRSTDSShortcutsSheet() }
        .sheet(isPresented: $showAbout) { FIRSTDSAboutSheet() }
    }

    private var content: some View {
        ZStack(alignment: .topLeading) {
            // 第一行：Team Number / Window Mode / Game Data
            label("Team Number", CGRect(x: 0, y: 0, width: 125, height: labelHeight))
            label("Window Mode", CGRect(x: 125, y: 0, width: 124, height: labelHeight))
            label("Game Data", CGRect(x: 249, y: 0, width: 124, height: labelHeight))
            FIRSTDSTextField(title: "Team Number", text: $teamText, size: CGSize(width: 115, height: fieldHeight),
                             enabled: !connectionLocked, onCommit: applyTeam)
                .firstDSFrame(CGRect(x: 5, y: 22, width: 115, height: fieldHeight))
                .focused($teamFieldFocused)
                .onChange(of: teamText) { _, value in
                    let digits = value.filter(\.isNumber)
                    if digits != value { teamText = digits }
                }
                .onChange(of: teamFieldFocused) { _, focused in if !focused { applyTeam() } }
            picker("Window Mode", selection: Binding<String?>(get: { "Dock" }, set: { _ in }),
                   options: ["Dock"], CGRect(x: 125, y: 22, width: 124, height: fieldHeight), enabled: false,
                   help: unavailable)
            FIRSTDSTextField(title: "Game Data", text: $model.gameData, size: CGSize(width: 114, height: fieldHeight),
                             enabled: !connectionLocked, mono: false)
                .firstDSFrame(CGRect(x: 254, y: 22, width: 114, height: fieldHeight))

            // 四个开关
            toggle("Team Number Required", on: true, CGRect(x: 5, y: 59, width: 199, height: rowHeight), help: unavailable)
            toggle("Allow Joysticks in Auto", on: false, CGRect(x: 5, y: 96, width: 196, height: rowHeight), help: unavailable)
            toggle("Enable Gamepad Slot Shortcuts", on: true, CGRect(x: 5, y: 133, width: 249, height: rowHeight), help: unavailable)
            toggle("Use WiFi Static Address", on: false, CGRect(x: 5, y: 170, width: 200, height: rowHeight), help: unavailable)

            // 比赛信息
            label("Event Name", CGRect(x: 5, y: 221, width: 182, height: labelHeight))
            label("Match Number", CGRect(x: 187, y: 221, width: 182, height: labelHeight))
            FIRSTDSTextField(title: "Event Name", text: $eventDraft, size: CGSize(width: 177, height: fieldHeight), mono: false)
                .firstDSFrame(CGRect(x: 5, y: 244, width: 177, height: fieldHeight))
            FIRSTDSTextField(title: "Match Number", text: .constant("0"), size: CGSize(width: 172, height: fieldHeight),
                             enabled: false)
                .firstDSFrame(CGRect(x: 192, y: 244, width: 172, height: fieldHeight))
                .help(unavailable)
            FIRSTDSPicker(title: "Match Type", id: \.self,
                          selection: Binding<String?>(get: { Self.matchTypeNames[Int(matchTypeDraft)] },
                                                       set: { matchTypeDraft = UInt8(Self.matchTypeNames.firstIndex(of: $0 ?? "") ?? 0) }),
                          options: Array(Self.matchTypeNames.dropFirst()),
                          label: { $0 }, color: { _ in FIRSTDS.text }, size: CGSize(width: 177, height: fieldHeight))
                .firstDSFrame(CGRect(x: 5, y: 281, width: 177, height: fieldHeight))
            actionButton("Apply Match Info", CGRect(x: 192, y: 282, width: 177, height: 29)) { applyMatchInfo() }

            // 音量
            label("Sound Volume", CGRect(x: 5, y: 349, width: 99, height: 16))
            sliderLook
                .firstDSFrame(CGRect(x: 104, y: 332, width: 217, height: 50))
                .help(unavailable)
            label("50%", CGRect(x: 343, y: 349, width: 26, height: 16))

            // 机器人操作
            twoLineButton("Restart", "Robot Code", CGRect(x: 5, y: 401, width: 115, height: 58),
                          disabled: !model.commConnected || model.enabled || model.practiceActive || model.aiControlLocked) { confirmRestart = true }
            twoLineButton("Stop", "Robot Code", CGRect(x: 130, y: 401, width: 114, height: 58),
                          disabled: true, help: unavailable) {}
            actionButton("Reboot Robot", CGRect(x: 254, y: 401, width: 114, height: 58),
                         disabled: !model.commConnected || model.enabled || model.practiceActive || model.aiControlLocked) { confirmReboot = true }

            // 时间预设与关于
            twoLineButton("Reset Times", "To FTC", CGRect(x: 5, y: 478, width: 115, height: 58),
                          disabled: model.practiceActive || model.aiControlLocked) { applyFTCTimes() }
            twoLineButton("Reset Times", "To FRC", CGRect(x: 130, y: 478, width: 114, height: 58),
                          disabled: model.practiceActive || model.aiControlLocked) { model.applyPracticeTimingPreset(); loadDrafts() }
            twoLineButton("About MatchSticks", "Driver Station", CGRect(x: 254, y: 478, width: 114, height: 58)) {
                showAbout = true
            }
            actionButton("Keyboard Shortcuts", CGRect(x: 5, y: 555, width: 364, height: 40)) { showShortcuts = true }

            // 比赛模式开关
            toggle("Automatically Enable Teleop In Match Mode", on: false,
                   CGRect(x: 5, y: 614, width: 325, height: rowHeight), help: unavailable)
            toggle("Disable Auto When Timer Ends", on: false,
                   CGRect(x: 5, y: 651, width: 243, height: rowHeight), help: unavailable)

            // 四个时长
            let timeFields: [(title: String, x: CGFloat, width: CGFloat)] = [
                ("Start Delay", 10, 74), ("Auto Time", 105, 70), ("Tele Delay", 199, 70), ("Tele Time", 294, 67),
            ]
            ForEach(Array(timeFields.enumerated()), id: \.offset) { index, field in
                label(field.title, CGRect(x: field.x, y: 688, width: field.width, height: labelHeight))
                FIRSTDSTextField(title: field.title, text: Binding(get: { timeDrafts[index] },
                                                                   set: { timeDrafts[index] = $0.filter { $0.isNumber || $0 == ":" } }),
                                 size: CGSize(width: 83, height: fieldHeight), enabled: !model.practiceActive && !model.aiControlLocked,
                                 onCommit: { applyTimeDraft(index) })
                    .firstDSFrame(CGRect(x: 5 + CGFloat(index) * 93.5, y: 710, width: 83, height: fieldHeight))
            }

            // 字号
            label("Display Font Size", CGRect(x: 0, y: 761, width: 125, height: labelHeight))
            label("Console Font Size", CGRect(x: 125, y: 761, width: 124, height: labelHeight))
            label("Alerts Font Size", CGRect(x: 249, y: 761, width: 124, height: labelHeight))
            ForEach(Array([0, 1, 2].enumerated()), id: \.offset) { _, column in
                picker(["Display Font Size", "Console Font Size", "Alerts Font Size"][column],
                       selection: Binding<Int?>(get: { 12 }, set: { _ in }), options: [12],
                       CGRect(x: 5 + CGFloat(column) * 124.5, y: 784, width: column == 0 ? 115 : 114, height: fieldHeight),
                       enabled: false, help: unavailable)
            }

            // Dashboard 与日志
            label("Dashboard (Year: \(model.practiceSeasonYear))", CGRect(x: 5, y: 849, width: 364, height: 16))
            picker("Dashboard", selection: Binding<String?>(get: { model.dashboardSelection.first?.rawValue },
                                                                 set: { chooseDashboard($0) }),
                   options: ["None"] + DashboardKind.allCases.map(\.rawValue),
                   CGRect(x: 5, y: 870, width: 364, height: fieldHeight), enabled: true)
            toggle("Show Debug Graph", on: false, CGRect(x: 5, y: 921, width: 171, height: rowHeight), help: unavailable)
            actionButton("Open Log Viewer In Browser", CGRect(x: 5, y: 958, width: 364, height: 29)) {
                if let url = URL(string: "http://localhost:6768/") { NSWorkspace.shared.open(url) }
            }
            actionButton("Open Logs Folder", CGRect(x: 5, y: 993, width: 364, height: 31)) {
                let folder = AppSupportDirectory().subdirectory("Logs")
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            }
            label("The webpage is accessible at", CGRect(x: 8, y: 1044, width: 183, height: 16))
            Button {
                if let url = URL(string: "http://localhost:6768/") { NSWorkspace.shared.open(url) }
            } label: {
                Text("localhost:6768")
                    .font(FIRSTDS.label())
                    .foregroundStyle(FIRSTDS.text)
                    .underline()
            }
            .buttonStyle(.plain)
            .firstDSFrame(CGRect(x: 195, y: 1043, width: 94, height: 18))
            .help("Open Webpage")
        }
    }

    // MARK: 写回模型

    private func loadDrafts() {
        teamText = Self.formattedTeamNumber(model.teamNumber)
        eventDraft = model.competition
        matchTypeDraft = model.matchType
        timeDrafts = [model.practiceStartDelay, model.practiceAutoTime, model.practiceDelayTime, model.practiceTeleopTime]
            .map { FIRSTDSReadout.timerText(practiceRemaining: $0, enabledElapsed: nil) }
    }

    private func applyTeam() {
        guard let team = Int(teamText.trimmingCharacters(in: .whitespaces)), team >= 0, !connectionLocked else {
            teamText = model.teamNumber > 0 ? String(model.teamNumber) : ""
            return
        }
        model.teamNumber = team
    }

    private func applyMatchInfo() {
        model.competition = eventDraft
        model.matchType = matchTypeDraft
    }

    private func applyTimeDraft(_ index: Int) {
        let parts = timeDrafts[index].split(separator: ":", omittingEmptySubsequences: false).compactMap { Double($0) }
        let seconds = parts.count == 2 ? parts[0] * 60 + parts[1] : parts.first
        guard let seconds, seconds.isFinite, seconds >= 0 else { loadDrafts(); return }
        switch index {
        case 0: model.practiceStartDelay = seconds
        case 1: model.practiceAutoTime = seconds
        case 2: model.practiceDelayTime = seconds
        default: model.practiceTeleopTime = seconds
        }
        loadDrafts()
    }

    /// FTC 的时间表取官方设置文档示例里的那组：5 / 30 / 8 / 120。
    private func applyFTCTimes() {
        model.practiceStartDelay = 5
        model.practiceAutoTime = 30
        model.practiceDelayTime = 8
        model.practiceTeleopTime = 120
        loadDrafts()
    }

    private func chooseDashboard(_ raw: String?) {
        let kind = raw.flatMap { DashboardKind(rawValue: $0) }
        model.dashboardSelection = kind.map { [$0] } ?? []
        if !model.dashboardSelection.isEmpty { _ = model.launchSelectedDashboards() }
    }

    // MARK: 版式

    private func label(_ title: String, _ rect: CGRect) -> some View {
        Text(title)
            .font(FIRSTDS.label())
            .foregroundStyle(FIRSTDS.text)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .firstDSFrame(rect)
    }

    private func picker(_ title: String, selection: Binding<Int?>, options: [Int],
                        _ rect: CGRect, enabled: Bool, help: String = "") -> some View {
        FIRSTDSPicker(title: title, id: \.self, selection: selection, options: options,
                      label: { String($0) }, color: { _ in FIRSTDS.text }, size: rect.size, enabled: enabled)
            .firstDSFrame(rect)
            .help(help.isEmpty ? title : help)
    }

    private func picker(_ title: String, selection: Binding<String?>, options: [String],
                        _ rect: CGRect, enabled: Bool, help: String = "") -> some View {
        FIRSTDSPicker(title: title, id: \.self, selection: selection, options: options,
                      label: { $0 }, color: { _ in FIRSTDS.text }, size: rect.size, enabled: enabled)
            .firstDSFrame(rect)
            .help(help.isEmpty ? title : help)
    }

    private func toggle(_ title: String, on: Bool, _ rect: CGRect, help: String = "") -> some View {
        HStack(spacing: 10) {
            FIRSTDSToggle(isOn: .constant(on), enabled: false)
            Text(title)
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
        }
        .firstDSFrame(rect)
        .help(help.isEmpty ? unavailable : help)
        .accessibilityElement(children: .combine)
    }

    private func actionButton(_ title: String, _ rect: CGRect, disabled: Bool = false, help: String = "",
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .firstDSSize(rect.size)
                .background(FIRSTDS.control, in: RoundedRectangle(cornerRadius: L.controlRadius, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(FIRSTDSPlainButtonStyle())
        .firstDSFrame(rect)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .help(help.isEmpty ? title : help)
    }

    private func twoLineButton(_ line1: String, _ line2: String, _ rect: CGRect, disabled: Bool = false,
                               help: String = "", action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 0) {
                Text(line1).frame(height: 22)
                Text(line2).frame(height: 22)
            }
            .font(FIRSTDS.label())
            .foregroundStyle(FIRSTDS.text)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .firstDSSize(rect.size)
            .background(FIRSTDS.control, in: RoundedRectangle(cornerRadius: L.controlRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(FIRSTDSPlainButtonStyle())
        .firstDSFrame(rect)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .help(help.isEmpty ? "\(line1) \(line2)" : help)
    }

    /// 音量滑杆的样子（轨道加圆滑块，停在 50%）。本应用没有音量设置，只画出样子。
    private var sliderLook: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color(sRGBHex: 0x1A1A1A))
                .overlay(Capsule().strokeBorder(FIRSTDS.toggleOffBorder, lineWidth: 1))
                .frame(width: 217, height: 6)
            Circle().fill(Color.white).frame(width: 20, height: 20).offset(x: 98)
        }
        .frame(width: 217, height: 20)
        .opacity(0.5)
    }
}

/// Keyboard Shortcuts 窗口：列出本应用真实接通的全局快捷键。
struct FIRSTDSShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let shortcuts: [(key: String, action: String)] = [
        ("Space", tr("急停。已连接时随时生效。")),
        ("Return", tr("失能。")),
        ("Backspace", tr("A-Stop：自主阶段失能，练习赛继续。")),
        ("[ + ] + \\", tr("使能机器人（需已连接、无急停、停机键可用）。")),
        ("Esc + I", tr("复位急停（先请求重启机器人程序）。")),
        ("F1", tr("重新枚举手柄。")),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keyboard Shortcuts")
                .font(FIRSTDS.label(16, weight: .bold))
                .foregroundStyle(FIRSTDS.text)
            // 只有三个停机键走全局监听（且要先有「输入监控」权限），其余只在应用位于前台时生效。
            Text(tr("急停、失能和 A-Stop 在授权「输入监控」后，应用处于后台时同样生效；其余快捷键只在应用位于前台时生效。"))
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.muted)
            ForEach(Array(shortcuts.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .top, spacing: 12) {
                    Text(item.key)
                        .font(FIRSTDS.mono())
                        .foregroundStyle(FIRSTDS.text)
                        .frame(width: 90, alignment: .leading)
                    Text(item.action)
                        .font(FIRSTDS.label())
                        .foregroundStyle(FIRSTDS.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(FIRSTDSPlainButtonStyle())
                    .font(FIRSTDS.label(weight: .medium))
                    .foregroundStyle(FIRSTDS.text)
                    .padding(.horizontal, 16)
                    .frame(height: 28)
                    .background(FIRSTDS.control, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.controlRadius, style: .continuous))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 480)
        .background(FIRSTDS.background)
        .environment(\.colorScheme, .dark)
    }
}

/// About 窗口。
struct FIRSTDSAboutSheet: View {
    @Environment(\.dismiss) private var dismiss

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MatchSticks Driver Station")
                .font(FIRSTDS.label(16, weight: .bold))
                .foregroundStyle(FIRSTDS.text)
            Text(version)
                .font(FIRSTDS.mono())
                .foregroundStyle(FIRSTDS.muted)
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(FIRSTDSPlainButtonStyle())
                    .font(FIRSTDS.label(weight: .medium))
                    .foregroundStyle(FIRSTDS.text)
                    .padding(.horizontal, 16)
                    .frame(height: 28)
                    .background(FIRSTDS.control, in: RoundedRectangle(cornerRadius: FIRSTDS.Layout.controlRadius, style: .continuous))
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 6)
        }
        .padding(20)
        .frame(width: 360)
        .background(FIRSTDS.background)
        .environment(\.colorScheme, .dark)
    }
}
