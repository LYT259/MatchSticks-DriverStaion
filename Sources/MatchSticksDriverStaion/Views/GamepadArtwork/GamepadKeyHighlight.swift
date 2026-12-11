import SwiftUI
import DSCore

/// 键面高亮。配色沿用 A/B/X/Y 的既有反馈：强调色 32% 填充、3pt 描边、同色辉光；
/// 形状换成素材里真实的键面（见 GamepadKeyShapes），描边贴着键的边缘走。
/// 松开时不可见，但视图留在原处，悬停提示照常出现，范围就是键面本身。
struct GamepadKeyHighlight: View {
    let shape: GamepadKeyShape
    let spec: GamepadArtworkSpec
    let container: CGSize
    let pressed: Bool
    /// 下压方向（显示坐标下的单位向量）。按下时沿它从键根到键尖轻微变暗，表示这一端被压下去。
    var dip: CGPoint? = nil
    var help: String? = nil

    /// 按下时键尖比键根暗多少（黑色叠加的不透明度）。
    static let dipShade: Double = 0.16

    var body: some View {
        let path = shape.path(spec: spec, in: container)
        ZStack {
            path.fill(Color.accentColor.opacity(pressed ? 0.32 : 0))
            if pressed, let dip { path.fill(dipShade(towards: dip)) }
        }
        .frame(width: container.width, height: container.height, alignment: .topLeading)
        .overlay(path.stroke(Color.accentColor.opacity(pressed ? 1 : 0),
                             style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)))
        .shadow(color: Color.accentColor.opacity(pressed ? 0.65 : 0), radius: 5)
        .contentShape(path)
        .modifier(KeyTooltip(text: help))
    }

    /// 渐变落在被填充形状自己的外接矩形里：从键根一侧的中点出发，到键尖一侧的中点。
    private func dipShade(towards dip: CGPoint) -> LinearGradient {
        LinearGradient(
            colors: [Color.black.opacity(0), Color.black.opacity(Self.dipShade)],
            startPoint: UnitPoint(x: 0.5 - dip.x * 0.5, y: 0.5 - dip.y * 0.5),
            endPoint: UnitPoint(x: 0.5 + dip.x * 0.5, y: 0.5 + dip.y * 0.5))
    }
}

private struct KeyTooltip: ViewModifier {
    let text: String?
    func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}
