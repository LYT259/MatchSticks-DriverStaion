import SwiftUI
import DSCore

/// 右栏的 Logs 页（官方叫 Console Log）：机器人控制台输出，右上角是弹出和清空两个图标键。
struct FIRSTDSConsolePage: View {
    let model: DSModel
    @State private var clearedUpTo = 0

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    /// 机器人控制台行；清空之后只显示新来的。
    private var lines: [LogLine] {
        model.stdoutLines.filter { $0.id > clearedUpTo }.sorted { $0.id < $1.id }
    }

    var body: some View {
        FIRSTDSCard {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(lines) { line in
                            Text(line.text)
                                .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                                .foregroundStyle(FIRSTDS.text)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .onChange(of: lines.last?.id) { _, last in
                    if let last { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: L.cornerButtonGap) {
                FIRSTDSSquareButton(icon: .popOut, size: L.cornerButtonSize, disabled: true, help: "Pop out console log") {}
                FIRSTDSSquareButton(icon: .clear, size: L.cornerButtonSize,
                                    disabled: lines.isEmpty, help: "Clear logs") {
                    clearedUpTo = lines.last?.id ?? clearedUpTo
                }
            }
            .padding(.top, L.cornerButtonTop - L.pagesY)
            .padding(.trailing, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityLabel("Console Log")
    }
}

/// 右栏的 Display and Alerts 页：左半是 Display，中间一道竖条，右半是 Alerts，各带一枚弹出键。
struct FIRSTDSDisplayAlertsPage: View {
    let model: DSModel

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    var body: some View {
        HStack(spacing: 0) {
            FIRSTDSCard {
                ZStack(alignment: .topLeading) {
                    FIRSTDSDisplayText(model: model)
                    Text("Display")
                        .font(FIRSTDS.label(12, weight: .bold))
                        .foregroundStyle(FIRSTDS.muted)
                        .padding(.leading, 10)
                        .padding(.top, 14)
                }
            }
            .frame(width: L.displayPaneWidth)
            .overlay(alignment: .topTrailing) {
                popOut("Pop out display")
                    .padding(.top, L.cornerButtonTop - L.pagesY)
                    .padding(.trailing, 8)
            }
            Color.clear.frame(width: 3)
            Rectangle().fill(Color(sRGBHex: 0xB0B0B0)).frame(width: 4)
            Color.clear.frame(width: 3)
            FIRSTDSCard {
                FIRSTDSAlertsTable(model: model, title: "Alerts")
            }
            .frame(maxWidth: .infinity)
            .overlay(alignment: .topTrailing) {
                popOut("Pop out alerts")
                    .padding(.top, L.cornerButtonTop - L.pagesY)
                    .padding(.trailing, 8)
            }
        }
        .frame(maxWidth: .infinity, minHeight: L.pagesHeight, maxHeight: .infinity, alignment: .topLeading)
    }

    private func popOut(_ help: String) -> some View {
        FIRSTDSSquareButton(icon: .popOut, size: L.cornerButtonSize, disabled: true, help: help) {}
    }
}

/// Display：机器人发来的 ANSI 文字。NI 协议下机器人不报这路文字，所以是空白的一块。
struct FIRSTDSDisplayText: View {
    let model: DSModel

    var body: some View {
        Color.clear
            .accessibilityLabel("Display")
    }
}

/// Alerts：Active / Group / Level / Text 四列，内容是机器人上报的错误和警告。
struct FIRSTDSAlertsTable: View {
    let model: DSModel
    /// 为 nil 时撑满外层卡片宽度（全宽 Display and Alerts 页）；固定宽度仅用于需要限定列宽的场景。
    var width: CGFloat? = nil
    /// 可选顶部标题（位于右上角 32×32 Pop-out 键左侧的预留顶栏中）。
    var title: String? = nil
    /// 顶部为 32×32 Pop-out 浮层留出的高度，保证浮层永不遮挡表头与第一行告警。
    static let topOverlayClearance: CGFloat = 42
    static let tableFontSize: CGFloat = 10.5
    static let activeWidth: CGFloat = 45
    static let groupWidth: CGFloat = 38
    static let levelWidth: CGFloat = 44

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .leading) {
                Color.clear
                if let title {
                    Text(title)
                        .font(FIRSTDS.label(12, weight: .bold))
                        .foregroundStyle(FIRSTDS.muted)
                        .padding(.leading, 10)
                        .padding(.trailing, FIRSTDS.Layout.cornerButtonSize.width + 16)
                }
            }
            .frame(height: Self.topOverlayClearance)
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)
            header
            if model.errorMessages.isEmpty {
                Text("No alerts")
                    .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                    .foregroundStyle(FIRSTDS.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.errorMessages.enumerated()), id: \.offset) { _, message in
                            row(message)
                        }
                    }
                }
            }
        }
        .frame(width: width, alignment: .topLeading)
        .frame(maxWidth: width == nil ? .infinity : nil, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .accessibilityLabel("Alerts")
    }

    private var header: some View {
        HStack(spacing: 0) {
            column("Active", width: Self.activeWidth)
            column("Group", width: Self.groupWidth)
            column("Level", width: Self.levelWidth)
            column("Text", width: nil)
        }
        .font(FIRSTDS.mono(Self.tableFontSize))
        .foregroundStyle(FIRSTDS.muted)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 20)
    }

    private func column(_ title: String, width: CGFloat?) -> some View {
        Text(title)
            .lineLimit(1)
            .frame(width: width, alignment: .leading)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }

    private func row(_ message: NICodec.ErrorMessage) -> some View {
        let isError = message.flags & 0x01 != 0
        let level = isError ? "High" : "Medium"
        return HStack(spacing: 0) {
            Capsule()
                .fill(FIRSTDS.barOn)
                .frame(width: 22, height: 7)
                .frame(width: Self.activeWidth, alignment: .leading)
            Text("Robot")
                .lineLimit(1)
                .frame(width: Self.groupWidth, alignment: .leading)
            Text(level)
                .lineLimit(1)
                .foregroundStyle(isError ? FIRSTDS.barOff : FIRSTDS.seriesLostPackets)
                .frame(width: Self.levelWidth, alignment: .leading)
            Text(message.details.isEmpty ? message.location : message.details)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(FIRSTDS.mono(Self.tableFontSize))
        .foregroundStyle(FIRSTDS.text)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 20)
    }
}
