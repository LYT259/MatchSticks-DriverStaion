import SwiftUI
import DSCore

/// FIRST Driver Station 的日志页与告警页。
///
/// 条目名取自程序里的文案表（LogPage_*、Alerts_* 键）；这两页没有官方截图可对照，
/// 版式按主界面的卡片风格排，尚未逐像素核对。内容都是真实数据：日志取应用事件与机器人标准输出，
/// 告警取机器人上报的错误 / 警告消息。
struct FIRSTDSLogPage: View {
    let model: DSModel
    @State private var clearedUpTo = 0

    private var lines: [LogLine] {
        (model.dsEvents + model.stdoutLines)
            .filter { $0.id > clearedUpTo }
            .sorted { $0.id < $1.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                toolbarButton("trash", help: "Clear Logs") { clearedUpTo = lines.last?.id ?? clearedUpTo }
                    .disabled(lines.isEmpty)
                toolbarButton("arrow.up.right", help: "Pop Out") {}
                    .disabled(true)
                FIRSTDSCard {
                    Text("Console · \(lines.count)")
                        .font(FIRSTDS.label())
                        .foregroundStyle(FIRSTDS.text)
                        .padding(.leading, 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                .frame(height: 27)
            }
            FIRSTDSCard {
                if lines.isEmpty {
                    Text("No log messages")
                        .font(FIRSTDS.label())
                        .foregroundStyle(FIRSTDS.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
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
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                        }
                        .onChange(of: lines.last?.id) { _, last in
                            if let last { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 5)
        .padding(.top, 7.5)
        .padding(.bottom, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func toolbarButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(FIRSTDS.text)
                .frame(width: 27, height: 27)
                .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// 告警页：Active / Group / Level / Text 四列。
struct FIRSTDSAlertsPage: View {
    let model: DSModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if model.errorMessages.isEmpty {
                Text("No alerts")
                    .font(FIRSTDS.label())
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
        .padding(.horizontal, 5)
        .padding(.top, 7.5)
        .padding(.bottom, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 0) {
            column("Active", width: 70)
            column("Group", width: 110)
            column("Level", width: 80)
            column("Text", width: nil)
        }
        .font(FIRSTDS.label(FIRSTDS.smallMonoSize))
        .foregroundStyle(FIRSTDS.muted)
        .padding(.horizontal, 10)
        .frame(height: 24)
    }

    private func column(_ title: String, width: CGFloat?) -> some View {
        Text(title)
            .lineLimit(1)
            .frame(width: width, alignment: .leading)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }

    private func row(_ message: NICodec.ErrorMessage) -> some View {
        let isError = message.flags & 0x01 != 0
        return HStack(spacing: 0) {
            FIRSTDSBar(on: true)
                .frame(width: 38)
                .frame(width: 70, alignment: .leading)
            Text("Robot")
            Text(isError ? "High" : "Medium")
                .foregroundStyle(isError ? FIRSTDS.barOff : FIRSTDS.aStop)
            Text(message.details.isEmpty ? message.location : message.details)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
        .foregroundStyle(FIRSTDS.text)
        .padding(.horizontal, 10)
        .frame(height: 20)
    }
}
