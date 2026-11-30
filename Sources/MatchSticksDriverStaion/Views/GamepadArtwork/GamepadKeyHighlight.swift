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

/// 扳机高亮：只画正面看得见的那一段，亮度跟随行程。
struct GamepadTriggerHighlight: View {
    let trigger: GamepadKeyShapes.Trigger
    let spec: GamepadArtworkSpec
    let container: CGSize
    /// 手柄原图，透明通道用来裁掉露出手柄轮廓之外的部分。
    let artwork: NSImage
    /// 0…1 的行程；数字扳机按下为 1、松开为 0。
    let depth: Float
    var help: String? = nil

    /// 亮度 = 起始不透明度 + 满行程增量 × 行程：半按约 0.55，全按 0.80，静止不画。
    static let restingOpacity: Double = 0.30
    static let fullPullOpacity: Double = 0.50

    private var opacity: Double {
        Self.restingOpacity + Self.fullPullOpacity * Double(min(1, max(0, depth)))
    }

    var body: some View {
        Group {
            switch trigger {
            case .face(let points):
                let path = GamepadKeyShape.polygon(points).path(spec: spec, in: container)
                path.fill(Color.accentColor.opacity(depth > 0.01 ? opacity : 0))
                    .overlay(path.stroke(Color.accentColor.opacity(depth > 0.01 ? 1 : 0),
                                         style: StrokeStyle(lineWidth: 3, lineJoin: .round)))
                    .contentShape(path)
            case .band(let seam):
                let band = band(seam)
                band.fill(Color.accentColor.opacity(depth > 0.01 ? opacity : 0))
                    .mask(alignment: .topLeading) { silhouette }
                    .contentShape(band)
            }
        }
        .frame(width: container.width, height: container.height, alignment: .topLeading)
        .modifier(KeyTooltip(text: help))
    }

    /// 缝线以上的一大片（远高于手柄）；真正的上沿由手柄轮廓裁出来。
    private func band(_ seam: [CGPoint]) -> Path {
        var path = Path()
        let points = seam.map { spec.displayPoint($0, in: container) }
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: CGPoint(x: first.x, y: -container.height))
        for point in points { path.addLine(to: point) }
        path.addLine(to: CGPoint(x: last.x, y: -container.height))
        path.closeSubpath()
        return path
    }

    private var silhouette: some View {
        let frame = spec.displayFrame(in: container)
        return Image(nsImage: artwork)
            .resizable()
            .interpolation(.high)
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
    }
}

private struct KeyTooltip: ViewModifier {
    let text: String?
    func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}
