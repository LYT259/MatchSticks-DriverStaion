import SwiftUI
import DSCore

struct RobotView: View {
    let model: DSModel

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                networkPanel
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        resourcesPanel.frame(minWidth: 220, maxWidth: .infinity)
                        canPanel.frame(minWidth: 220, maxWidth: .infinity)
                        powerPanel.frame(minWidth: 220, maxWidth: .infinity)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 16) {
                        HStack(alignment: .top, spacing: 16) {
                            resourcesPanel.frame(maxWidth: .infinity)
                            canPanel.frame(maxWidth: .infinity)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        powerPanel
                    }
                }
                versionsPanel
                RobotHistoryView(model: model)
            }
            .padding(24)
        }
    }

    private var networkPanel: some View {
        DSPanel(title: tr("连接检查")) {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 14) {
                    connectionRow(tr("机器人通信"), detail: model.connectionDetail,
                                  symbol: "antenna.radiowaves.left.and.right", active: model.commConnected)
                    connectionRow(tr("机器人无线电"), detail: model.radioReachable ? tr("已响应") : tr("尚未检测到响应"),
                                  symbol: "wifi", active: model.radioReachable)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    DSMetric(title: tr("当前丢包率"), value: model.commConnected ? String(format: "%.1f%%", model.lossPercent) : "—",
                             symbol: "waveform.path")
                    Text(tr("累计发送 %d · 接收 %d", Int(model.txCount), Int(model.rxCount)))
                        .font(.caption).monospacedDigit().foregroundStyle(DSTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(alignment: .top) {
                Label(model.manualIP == "172.22.11.2" ? tr("已配置 USB 直连地址") : tr("USB 直连地址未手动指定"), systemImage: "cable.connector")
                Spacer()
                Text(tr("FMS：不提供连接"))
            }
            .font(.caption).foregroundStyle(DSTheme.textSecondary)
        }
    }

    private var resourcesPanel: some View {
        let resources = RobotResources(model)
        return DSPanel(title: tr("机器人资源"), fillHeight: true) {
            if resources.hasData {
                ForEach(resources.cores.indices, id: \.self) { core in
                    let load = resources.cores[core]
                    VStack(spacing: 6) {
                        metricRow("CPU \(core)", value: load?.text ?? "—")
                        if let load {
                            ProgressView(value: load.percent, total: RobotCPULoad.domain.upperBound)
                                .accessibilityLabel("CPU \(core)")
                                .tint(load.high ? DSTheme.danger : DSTheme.accent)
                                .controlSize(.small)
                        }
                    }
                }
                if !resources.cores.isEmpty { Divider() }
                metricRow(tr("空闲内存"), value: resources.memoryText ?? "—")
                metricRow(tr("可用磁盘"), value: model.diskFree.map {
                    String(format: "%.1f GB", Double($0) / 1e9)
                } ?? tr("待复核"))
            } else {
                emptyTelemetry
            }
        }
    }

    private var canPanel: some View {
        let can = RobotCANTelemetry(model)
        return DSPanel(title: tr("CAN 总线"), fillHeight: true) {
            metricRow(tr("总线利用率"), value: can.utilizationText)
            Divider()
            metricRow(tr("总线离线次数"), value: can.busOffText)
            metricRow(tr("发送缓冲区已满"), value: can.txFullText)
            metricRow(tr("接收错误"), value: can.rxErrorText)
            metricRow(tr("发送错误"), value: can.txErrorText)
        }
    }

    private var powerPanel: some View {
        DSPanel(title: tr("电源与故障计数"), fillHeight: true) {
            metricRow(tr("电池电压"), value: telemetry(String(format: "%.2f V", model.batteryVolts)))
            metricRow(tr("通信失能故障"), value: telemetry("\(model.disableFaults.comms)"))
            metricRow(tr("12 V 失能故障"), value: telemetry("\(model.disableFaults.twelveV)"))
            Divider()
            metricRow(tr("6 V 电源故障"), value: telemetry("\(model.railFaults.sixV)"))
            metricRow(tr("5 V 电源故障"), value: telemetry("\(model.railFaults.fiveV)"))
            metricRow(tr("3.3 V 电源故障"), value: telemetry("\(model.railFaults.threeV)"))
        }
    }

    private var versionsPanel: some View {
        DSPanel(title: tr("设备版本"), subtitle: model.commConnected ? nil : tr("未连接；如有记录，显示上次收到的版本")) {
            if model.versionEntries.isEmpty {
                Text(tr("尚未收到版本信息。连接后由机器人程序提供。"))
                    .font(.callout).foregroundStyle(DSTheme.textSecondary)
            } else {
                ForEach(Array(model.versionEntries.enumerated()), id: \.offset) { _, entry in
                    metricRow(tr("%@ · 类型 %d", entry.name, Int(entry.deviceType)), value: entry.version)
                }
            }
        }
    }

    private func connectionRow(_ title: String, detail: String, symbol: String, active: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 17)).foregroundStyle(active ? DSTheme.successText : DSTheme.textSecondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(DSTheme.textSecondary).textSelection(.enabled)
            }
        }
    }

    private func metricRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(title).foregroundStyle(DSTheme.textSecondary)
            Spacer(minLength: 8)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.callout)
    }

    private var emptyTelemetry: some View {
        Label(model.commConnected ? tr("等待控制器回传资源数据") : tr("尚未连接机器人"), systemImage: "waveform.path")
            .font(.callout).foregroundStyle(DSTheme.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
    }

    private func telemetry(_ value: String) -> String { model.commConnected ? value : "—" }
}

/// 0x05 的各档已经是百分数。实时行和历史图只对显示范围做限制。
struct RobotCPULoad {
    static let domain = 0.0...100.0
    static let ticks = [0.0, 25, 50, 75, 100]
    let percent: Double
    var text: String { "\(Int(percent.rounded()))%" }
    var high: Bool { percent > 80 }

    init?(_ load: Float) {
        guard load.isFinite else { return nil }
        percent = min(Self.domain.upperBound, max(Self.domain.lowerBound, Double(load)))
    }
}

struct RobotResources {
    let cores: [RobotCPULoad?]
    let memoryText: String?
    let hasData: Bool

    var cpuSummary: String {
        cores.enumerated().map { index, load in
            "CPU \(index)  \(load?.text ?? "—")"
        }.joined(separator: "   ·   ")
    }

    @MainActor init(_ model: DSModel) {
        cores = model.commConnected ? model.cpuCores.map { loads in
            loads.count == 4 ? RobotCPULoad(loads.reduce(0, +)) : nil
        } : []
        if model.commConnected && model.hasRAMSample {
            let bytes = model.ramFreeBytes
            memoryText = (1..<1_000_000).contains(bytes) ? "<1 MB" : "\(Int((Double(bytes) / 1e6).rounded())) MB"
        } else {
            memoryText = nil
        }
        hasData = model.commConnected && (!cores.isEmpty || memoryText != nil || model.diskFree != nil)
    }
}

/// 0x0E 的总线利用率是 0–1 原始比例，与 0x05 CPU 的 0–100 刻度分开换算。
struct RobotCANUtilization: Equatable {
    static let domain = 0.0...100.0
    static let ticks = [0.0, 25, 50, 75, 100]
    let percent: Double
    var ratio: Double { percent / 100 }
    var text: String { String(format: "%.1f%%", percent) }

    /// 接受协议 0–1 原始比例，换算为 0–100 百分数并限制在显示范围内。
    init?(ratio: Float) {
        guard ratio.isFinite else { return nil }
        let scaled = min(Self.domain.upperBound, max(Self.domain.lowerBound, Double(ratio) * 100))
        percent = scaled == 0 ? 0 : scaled
    }

    /// 接受已换算的 0–100 历史曲线点，只做有限值校验与纵轴范围限制，不重复乘 100。
    init?(percent value: Double) {
        guard value.isFinite else { return nil }
        let clamped = min(Self.domain.upperBound, max(Self.domain.lowerBound, value))
        percent = clamped == 0 ? 0 : clamped
    }
}

struct RobotCANTelemetry: Equatable {
    let utilization: RobotCANUtilization?
    let busOffText: String
    let txFullText: String
    let rxErrorText: String
    let txErrorText: String

    var utilizationText: String { utilization?.text ?? "—" }

    var historySummary: String {
        tr("当前 %@ · 仅在机器人连接期间记录，不用离线零值填充曲线。", utilizationText)
    }

    @MainActor init(_ model: DSModel) {
        let hasSample = model.commConnected && model.hasCANSample
        utilization = hasSample ? RobotCANUtilization(ratio: model.can.utilizationPercent) : nil
        busOffText = hasSample ? "\(model.can.busOffCount)" : "—"
        txFullText = hasSample ? "\(model.can.txFullCount)" : "—"
        rxErrorText = hasSample ? "\(model.can.rxErrorCount)" : "—"
        txErrorText = hasSample ? "\(model.can.txErrorCount)" : "—"
    }
}
