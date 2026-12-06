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
                FIRSTDSDisplayText(model: model)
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
                FIRSTDSAlertsTable(model: model)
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
    /// 这一列的像素宽：右栏的告警半边和 OpModes 页的 Alerts 页签不一样宽。
    var width: CGFloat = 190

    private let activeWidth: CGFloat = 34
    private let groupWidth: CGFloat = 56
    private let levelWidth: CGFloat = 42

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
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
        .clipped()
        .accessibilityLabel("Alerts")
    }

    private var header: some View {
        HStack(spacing: 0) {
            column("Active", width: activeWidth)
            column("Group", width: groupWidth)
            column("Level", width: levelWidth)
            column("Text", width: nil)
        }
        .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
        .foregroundStyle(FIRSTDS.muted)
        .padding(.horizontal, 6)
        .frame(height: 22)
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
                .frame(width: activeWidth, alignment: .leading)
            Text("Robot").frame(width: groupWidth, alignment: .leading)
            Text(level)
                .foregroundStyle(isError ? FIRSTDS.barOff : FIRSTDS.seriesLostPackets)
                .frame(width: levelWidth, alignment: .leading)
            Text(message.details.isEmpty ? message.location : message.details)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
        .foregroundStyle(FIRSTDS.text)
        .padding(.horizontal, 6)
        .frame(height: 20)
    }
}
