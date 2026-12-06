import SwiftUI
import DSCore

/// 右栏的 Camera 页：Available Cameras 标题、弹出与 Refresh、提示文字和 View Camera。
///
/// 本应用不加载摄像头：没连接机器人时提示同官方，连接后提示没有找到摄像头；View Camera 始终不可用。
struct FIRSTDSCameraPage: View {
    let model: DSModel

    private var L: FIRSTDS.Layout.Type { FIRSTDS.Layout.self }

    private var message: String {
        model.commConnected ? "No cameras were found." : "Connect to a robot before loading cameras."
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Text("Available Cameras")
                .font(FIRSTDS.label(FIRSTDS.titleSize, weight: .bold))
                .foregroundStyle(FIRSTDS.text)
                .lineLimit(1)
                .fixedSize()
                .firstDSFrame(L.cameraTitle, in: L.secondaryPageRect)
            FIRSTDSSquareButton(icon: .popOut, size: L.cameraPopOut.size, disabled: true, help: "Pop out camera") {}
                .firstDSFrame(L.cameraPopOut, in: L.secondaryPageRect)
            HStack(spacing: 9) {
                FIRSTDSIconView(icon: .refresh, size: 15, tint: FIRSTDS.muted)
                Text("Refresh")
                    .font(FIRSTDS.label())
                    .foregroundStyle(FIRSTDS.muted)
            }
            .firstDSSize(L.cameraRefresh.size)
            .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: L.controlRadius, style: .continuous))
            .firstDSFrame(L.cameraRefresh, in: L.secondaryPageRect)
            .opacity(0.55)
            .help("Not available")
            .accessibilityLabel("Refresh")
            Text(message)
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.error)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .firstDSFrame(L.cameraMessage, in: L.secondaryPageRect)
            Text("View Camera")
                .font(FIRSTDS.label())
                .foregroundStyle(FIRSTDS.dim)
                .firstDSSize(L.cameraView.size)
                .background(FIRSTDS.button, in: RoundedRectangle(cornerRadius: L.controlRadius, style: .continuous))
                .firstDSFrame(L.cameraView, in: L.secondaryPageRect)
                .accessibilityLabel("View Camera")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
