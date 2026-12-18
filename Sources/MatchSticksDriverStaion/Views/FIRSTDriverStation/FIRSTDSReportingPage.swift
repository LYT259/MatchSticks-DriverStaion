import SwiftUI
import DSCore

/// 左栏的 Reporting 页：左边一块是 CAN、本机电池 / CPU / 内存、机器人地址和 FMS 的读数（六行等宽字），
/// 右边是 Versions 卡（DS / WPI / SC 三个版本，底部一条横向滚动条），下面一枚刷新键。读数全是真实状态。
struct FIRSTDSReportingPage: View {
    let model: DSModel
    let refresh: RobotRefreshFlow

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    var infoLines: [String] {
        var lines = FIRSTDSReadout.canLines(bus0: RobotCANTelemetry(model).utilization)
        lines += FIRSTDSReadout.dsLines(
            batteryPercent: model.macStatus.batteryPercent,
            cpuPercent: model.macStatus.systemCPUPercent,
            memoryUsedPercent: FIRSTDSReadout.memoryUsedPercent(totalBytes: model.macStatus.memory?.totalBytes,
                                                                usedBytes: model.macStatus.memory?.usedBytes))
        lines.append("IP: \(robotAddress)")
        lines.append("FMS: TCP: No   UDP: 0")
        return lines
    }

    /// 机器人的地址；没连接时同官方显示 Unknown。
    private var robotAddress: String {
        if case .connected(let host) = model.commState { return host }
        return "Unknown"
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
    }

    var body: some View {
        let page = L.primaryPageRect
        ZStack(alignment: .topLeading) {
            // 先把各行组合到同一张卡上，避免逐行绘制背景盖住前面的读数。
            FIRSTDSCard {
                ZStack(alignment: .topLeading) {
                    ForEach(Array(infoLines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                            .foregroundStyle(FIRSTDS.text)
                            .lineLimit(1)
                            .fixedSize()
                            .firstDSFrame(CGRect(x: 5, y: L.reportingFirstLineTop - L.reportingInfoCard.minY
                                                     + CGFloat(index) * L.reportingLinePitch,
                                                 width: L.reportingInfoCard.width - 5, height: 16))
                    }
                }
            }
            .firstDSFrame(L.reportingInfoCard, in: page)

            FIRSTDSCard {
                ZStack(alignment: .topLeading) {
                    Text("Versions")
                        .font(FIRSTDS.label(weight: .bold))
                        .foregroundStyle(FIRSTDS.text)
                        .firstDSFrame(CGRect(x: 0, y: -2, width: L.reportingVersionsCard.width, height: 24))
                    ForEach(Array(versionLines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(FIRSTDS.mono(FIRSTDS.smallMonoSize))
                            .foregroundStyle(FIRSTDS.text)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(width: L.reportingVersionsCard.width - 10, height: 16, alignment: .leading)
                            .clipped()
                            .firstDSFrame(CGRect(x: 0, y: L.reportingVersionLineTops[index] - L.reportingVersionsCard.minY,
                                                 width: L.reportingVersionsCard.width - 10, height: 16))
                    }
                    // 横向滚动条的滑块：一条 100×2 的浅灰线。
                    Capsule()
                        .fill(Color(sRGBHex: 0x8C8C8C))
                        .firstDSFrame(L.reportingScrollBar.offsetBy(dx: -L.reportingVersionsCard.minX,
                                                                   dy: -L.reportingVersionsCard.minY))
                }
            }
            .firstDSFrame(L.reportingVersionsCard, in: page)

            // 官方的刷新键是重新取一遍机器人的信息；这里接「刷新机器人连接」，已连接时不可用。
            FIRSTDSSquareButton(icon: .refresh, size: L.reportingRefresh.size,
                                fill: Color(sRGBHex: 0x3C3C3C), disabled: model.commConnected,
                                spin: refresh.isRefreshing, help: "Refresh") {
                refresh.request()
            }
            .firstDSFrame(L.reportingRefresh, in: page)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityLabel("Reporting")
    }

    private var versionLines: [String] {
        ["DS:  \(appVersion)",
         "WPI: \(model.versionEntries.first?.version ?? "Unknown")",
         "SC:  Unknown"]
    }
}
