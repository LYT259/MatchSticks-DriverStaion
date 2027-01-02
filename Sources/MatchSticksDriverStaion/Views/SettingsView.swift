import SwiftUI
import DSCore

// Preferences are not part of the connection draft: every control binds to DSModel and applies immediately.
struct SettingsView: View {
    @Bindable var model: DSModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                generalPanel
                updatePanel
                dashboardPanel
                audioPanel
                matchPanel
                loggingPanel
                diagnosticsPanel
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .font(.system(size: 13))
        }
        .background(DSTheme.canvas)
    }

    // 图标设置并入 General：不单独 settingsGroup、无灰色说明脚注；子分组标题在上、卡片均分全宽。
    private var generalPanel: some View {
        settingsGroup(tr("通用")) {
            settingsRow(tr("界面语言")) {
                DSSegmentedControl(title: tr("界面语言"), selection: $model.languageMode, options: [
                    DSSelectOption(value: LanguageMode.system, label: tr("跟随系统")),
                    DSSelectOption(value: LanguageMode.english, label: "English"),
                    DSSelectOption(value: LanguageMode.chinese, label: "简体中文"),
                ])
                .frame(width: 360)
            }
            settingsSeparator
            settingsRow(tr("外观")) {
                DSSegmentedControl(title: tr("外观"), selection: $model.appearanceMode, options: [
                    DSSelectOption(value: AppearanceMode.system, label: tr("跟随系统")),
                    DSSelectOption(value: AppearanceMode.light, label: tr("浅色")),
                    DSSelectOption(value: AppearanceMode.dark, label: tr("深色")),
                ])
                .frame(width: 360)
            }
            settingsSeparator
            settingsRow(tr("Mini UI 参考")) {
                // 选项名用官方产品名（FRC Driver Station = NI 经典款，FIRST Driver Station = 2027 新款）；
                // 持久化值仍是 niClassic / firstModern，老设置原样读回。
                DSSelectControl(title: tr("Mini UI 参考"), selection: $model.miniReferenceStyle, options:
                    MiniReferenceStyle.allCases.map {
                        DSSelectOption(value: $0, label: $0.displayName)
                    })
                    .frame(width: 220)
            }
            settingsSeparator
            settingsRow(tr("比赛年份")) {
                DSSelectControl(title: tr("比赛年份"), selection: $model.practiceSeasonYear,
                                options: model.practiceSeasonYearChoices.map { DSSelectOption(value: $0, label: String($0)) })
                    .frame(width: 120)
            }
            // 图标样式 × 图标外观两维互不重置，均直接绑定 model 即时生效并落独立键（PathBlender 式卡片）
            settingsSeparator
            settingsSubgroup(tr("图标样式")) {
                AppIconStyleCardPicker(title: tr("图标样式"), selection: $model.iconStyle)
            }
            settingsSeparator
            settingsSubgroup(tr("图标外观")) {
                AppIconAppearanceCardPicker(title: tr("图标外观"), style: model.iconStyle, selection: $model.iconAppearance)
            }
        }
    }

    private var dashboardPanel: some View {
        settingsGroup("Dashboard") {
            settingsRow(tr("Dashboard 应用")) {
                // 分段控件在窄行里先收窄（最窄 160），启动按钮始终保持完整一字，不会被挤成竖条。
                HStack(spacing: 10) {
                    DSMultiSelectControl(title: tr("Dashboard 应用"),
                                         selection: $model.dashboardSelection,
                                         options: DashboardKind.allCases.map { DSSelectOption(value: $0, label: $0.rawValue) })
                        .frame(minWidth: 160, maxWidth: 460)
                    Button(tr("启动 Dashboard")) { model.launchSelectedDashboards() }
                        .buttonStyle(DSActionStyle())
                        .lineLimit(1)
                        .fixedSize()
                        .disabled(model.dashboardSelection.isEmpty)
                        .help(model.dashboardSelection.isEmpty
                              ? tr("至少选择一个 Dashboard 才能启动")
                              : tr("同时启动所有选中的 Dashboard"))
                }
            }
        }
    }

    private var audioPanel: some View {
        settingsGroup(tr("声音")) {
            settingsRow(tr("播放阶段提示音")) {
                Toggle(tr("播放阶段提示音"), isOn: $model.soundsEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(DSTheme.accent)
            }
            settingsSeparator
            settingsRow(tr("播放使能/失能音效")) {
                Toggle(tr("播放使能/失能音效"), isOn: $model.enableDisableSoundsEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(DSTheme.accent)
            }
        }
    }

    // 软件更新：stable / beta 渠道（Sparkle 原生渠道过滤，每次加载 appcast 时重读 allowedChannels）。
    // 切换即时生效并持久化；UpdateCenter 在 GitHub 可达时立即重新检查（不可达则退避重试，见 ADR-0004）。
    private var updatePanel: some View {
        settingsGroup(tr("软件更新")) {
            settingsRow(tr("更新渠道")) {
                DSSegmentedControl(title: tr("更新渠道"), selection: $model.updateChannel, options: [
                    DSSelectOption(value: UpdateChannel.stable, label: tr("稳定版")),
                    DSSelectOption(value: UpdateChannel.beta, label: tr("测试版")),
                ])
                .frame(width: 360)
            }
        }
    }

    private var matchPanel: some View {
        settingsGroup(tr("比赛信息")) {
            settingsRow(tr("赛事名称")) {
                TextField(tr("可选"), text: $model.competition)
                    .textFieldStyle(DSTextFieldStyle())
                    .accessibilityLabel(tr("赛事名称"))
                    .frame(width: 240)
            }
            settingsSeparator
            settingsRow(tr("场次类型")) {
                DSSelectControl(title: tr("场次类型"), selection: $model.matchType, options: [
                    DSSelectOption(value: UInt8(0), label: tr("未指定")),
                    DSSelectOption(value: UInt8(1), label: tr("练习")),
                    DSSelectOption(value: UInt8(2), label: tr("资格赛")),
                    DSSelectOption(value: UInt8(3), label: tr("淘汰赛")),
                ])
                .frame(width: 240)
            }
            settingsSeparator
            settingsRow("Game Data") {
                TextField(tr("可选的游戏数据"), text: $model.gameData)
                    .textFieldStyle(DSTextFieldStyle())
                    .accessibilityLabel("Game Data")
                    .frame(width: 240)
            }
        }
    }

    private var loggingPanel: some View {
        settingsGroup(tr("日志与录制")) {
            settingsRow(tr("记录会话日志")) {
                Toggle(tr("记录会话日志"), isOn: $model.dslogEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(DSTheme.accent)
            }
            settingsSeparator
            settingsRow(tr("录制通信数据包")) {
                Toggle(tr("录制通信数据包"), isOn: $model.recording)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(DSTheme.accent)
            }
        }
    }

    // 诊断数据共享（ADR-0011）：默认关闭。开关、说明、状态行；没配上传地址的构建开关置灰并说明原因。
    private var diagnosticsPanel: some View {
        settingsGroup(tr("诊断数据")) {
            settingsRow(tr("共享诊断数据，帮助改进软件")) {
                Toggle(tr("共享诊断数据，帮助改进软件"), isOn: $model.diagnosticsSharing)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(DSTheme.accent)
                    .disabled(!model.diagnosticsSharingAvailable)
            }
            settingsSeparator
            Text(model.diagnosticsSharingAvailable ? tr("默认关闭。开启后，每次使能结束且网络可用时，自动上传一份连接诊断记录；上不了网就等能上网再发。记录包含队伍号与机器人 IP 地址、连接状态与收发时序，不含手柄输入、机器人程序输出、Game Data 和赛事名称。") : tr("这个构建没有配置上传地址，暂时无法共享。"))
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            if model.diagnosticsSharing {
                settingsSeparator
                settingsRow(tr("上传状态")) {
                    Text(model.diagnosticsPendingCount > 0
                         ? tr("已上传 %d 份，待发送 %d 份", model.diagnosticsUploadedCount, model.diagnosticsPendingCount)
                         : tr("已上传 %d 份，没有待发送的", model.diagnosticsUploadedCount))
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                }
            }
        }
    }

    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DSTheme.textPrimary)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .background(DSTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DSTheme.line))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    // 行布局：标题保持自身宽度，中间弹性空白占位，控件先拿到它需要的宽度。
    // 标题不能 frame(maxWidth: .infinity)——HStack 会把它和可伸缩的控件平分空间，控件最多拿到
    // 行宽的一半；「Dashboard 应用」行的启动按钮因此在非全屏窗口里被压成一个字一行的竖条。
    private func settingsRow<Control: View>(_ title: String,
                                            @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 16) {
            Text(title)
                .font(Self.rowTitleFont)
            Spacer(minLength: 0)
            control()
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(minHeight: 60)
    }

    /// 设置页行标题与子分组标题共用的字体。
    static let rowTitleFont = Font.system(size: 13, weight: .medium)

    // 全宽子分组（PathBlender preferences-icon-subgroup legend 式）：小标题在卡片上方，内容占满面板内宽。
    // 标题字体与 settingsRow 的行标题一致（13pt 中等、主文字色），和设置页其它行统一；
    // 标题与舞台间留足 14pt，避免选中外描边（外扩 5pt）贴近标题。
    private func settingsSubgroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(Self.rowTitleFont)
                .foregroundStyle(DSTheme.textPrimary)
            content()
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settingsSeparator: some View {
        Rectangle()
            .fill(DSTheme.line)
            .frame(height: 1)
            .frame(maxWidth: .infinity)
            .padding(.leading, 16)
    }
}
