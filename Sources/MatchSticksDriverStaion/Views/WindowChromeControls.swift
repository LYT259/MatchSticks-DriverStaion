import SwiftUI
import DSCore

// MARK: - 主窗口右上角的窗口级操作区（迷你驾驶台入口 / 更新角标 / GitHub Star）
//
// 由 WindowChromeAccessory 装进标题栏右端。入口点击经窗口流：打开 Mini 并收起主窗（Mini 关闭即返回）。

struct WindowChromeControls: View {
    let windowFlow: DriverStationWindowFlow
    let updates: UpdateCenter

    var body: some View {
        HStack(spacing: 10) {
            Button { windowFlow.send(.miniEntryTapped) } label: {
                Label(tr("迷你驾驶台"), systemImage: "pip")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(DSActionStyle())
            .help(tr("切换到迷你驾驶台；主窗口将隐藏，关闭迷你窗口即可返回。"))
            UpdateBadge(flow: updates.flow) { updates.requestRestartAndRelaunch() }
            GitHubStarButton()
        }
        .padding(.leading, 12)
    }
}
