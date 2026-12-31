import SwiftUI
import DSCore

// MARK: - 主窗口右上角的窗口级操作区（迷你驾驶台入口 / 更新角标 / GitHub Star）
//
// 放在主内容区顶部标题行右端，与页面标题垂直居中对齐，顶部与右侧保持与窗口其余控件统一的视觉边距，
// 同时让顶部标题栏完全留白，不影响窗口拖动、缩放、全屏与双击标题栏。

struct WindowChromeControls: View {
    let windowFlow: DriverStationWindowFlow
    let updates: UpdateCenter

    var body: some View {
        HStack(spacing: 10) {
            Button { windowFlow.send(.miniEntryTapped) } label: {
                Label(tr("迷你驾驶台"), systemImage: "pip")
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
            }
            .buttonStyle(DSActionStyle())
            .help(tr("切换到迷你驾驶台；主窗口将隐藏，关闭迷你窗口即可返回。"))
            UpdateBadge(flow: updates.flow) { updates.requestRestartAndRelaunch() }
            GitHubStarButton()
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }
}
