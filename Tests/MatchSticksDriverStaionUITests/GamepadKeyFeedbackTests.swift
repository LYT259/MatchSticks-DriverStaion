import AppKit
import SwiftUI
import DSCore

/// 按键反馈按真实键形点亮。几何断言对照素材像素；渲染断言把真实的 GamepadSkinView 托管到
/// 离屏窗口、用脚本输入点亮按键、按屏幕层级合成后取样（模拟输入，不接实体手柄）。
@MainActor
func gamepadKeyFeedbackTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    keyShapeGeometryTests(check)
    keyFeedbackRenderTests(check)
}

// MARK: - 几何：键形落在素材的真实按键上

private func imagePointsPath(_ shape: GamepadKeyShape) -> Path {
    var path = Path()
    // 直接在原图坐标里连原始顶点（不切角），点在多边形内的判断才和标定数值一一对应。
    path.addLines(rawPoints(shape))
    path.closeSubpath()
    return path
}

/// 渲染时实际画出来的顶点（多边形已切角）。
private func shapePoints(_ shape: GamepadKeyShape) -> [CGPoint] { shape.points }

/// 多边形原始顶点（不切角），几何断言用。
private func rawPoints(_ shape: GamepadKeyShape) -> [CGPoint] {
    if case .polygon(let points) = shape { return points }
    if case .ellipse(let rect) = shape {
        return (0..<48).map { step in
            let angle = Double(step) * 2 * Double.pi / 48
            return CGPoint(x: rect.midX + rect.width / 2 * CGFloat(cos(angle)), y: rect.midY + rect.height / 2 * CGFloat(sin(angle)))
        }
    }
    return []
}

private func centroid(_ points: [CGPoint]) -> CGPoint {
    guard !points.isEmpty else { return .zero }
    return CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count),
                   y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
}

/// 素材按原始像素读出（首行在上）：亮度和透明度，颜色按直通 alpha 还原。
private func artworkPixels(_ name: String) -> (width: Int, height: Int, luminance: [Double], alpha: [Double])? {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/MatchSticksDriverStaion/Resources/Gamepads/\(name).png")
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    let width = image.width, height = image.height
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
    var luminance = [Double](repeating: 0, count: width * height), alpha = [Double](repeating: 0, count: width * height)
    // CGContext 位图缓冲的第 0 行就是图像的顶行，按「首行在上」直接读。
    for index in 0..<(width * height) {
        let offset = index * 4
        let a = Double(bytes[offset + 3]) / 255
        alpha[index] = a
        luminance[index] = a > 0 ? (Double(bytes[offset]) * 0.299 + Double(bytes[offset + 1]) * 0.587 + Double(bytes[offset + 2]) * 0.114) / 255 / a : 0
    }
    return (width, height, luminance, alpha)
}

private func keyShapeGeometryTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    // 方向键：四个方向各占一块、互不重叠；形状落在标定的方向键框附近，按下方向的那块在该方向一侧。
    for skin in [GamepadSkin.direwolf4, .dualshock4, .dualsense, .xboxSeries, .f310, .generic] {
        let spec = GamepadArtworkCatalog.spec(for: skin)
        guard let rect = spec.regions[.dpad], let up = GamepadKeyShapes.dpad(.up, for: skin),
              let down = GamepadKeyShapes.dpad(.down, for: skin), let left = GamepadKeyShapes.dpad(.left, for: skin),
              let right = GamepadKeyShapes.dpad(.right, for: skin) else {
            check(false, "\(skin.rawValue) 四个方向都有键形")
            continue
        }
        let shapes: [(GamepadDirection, GamepadKeyShape)] = [(.up, up), (.down, down), (.left, left), (.right, right)]
        let paths = shapes.map { ($0.0, imagePointsPath($0.1), $0.1) }
        for (direction, _, shape) in paths {
            let centre = centroid(shapePoints(shape))
            let box = shape.bounds
            let near = rect.insetBy(dx: -8, dy: -8)
            let onSide: Bool
            switch direction {
            case .up: onSide = centre.y < rect.midY
            case .down: onSide = centre.y > rect.midY
            case .left: onSide = centre.x < rect.midX
            case .right: onSide = centre.x > rect.midX
            }
            check(near.contains(box), "\(skin.rawValue) \(direction.rawValue) 键形落在方向键上（\(box)）")
            check(onSide && box.width > 12 && box.height > 12, "\(skin.rawValue) \(direction.rawValue) 键形在该方向一侧")
        }
        // 相邻方向不重叠：按 1 像素步长在方向键框里找同时落在两块里的点。
        for (a, b) in [(GamepadDirection.up, GamepadDirection.right), (.right, .down), (.down, .left), (.left, .up)] {
            let pathA = paths.first { $0.0 == a }!.1, pathB = paths.first { $0.0 == b }!.1
            var overlap = 0
            var y = rect.minY
            while y <= rect.maxY {
                var x = rect.minX
                while x <= rect.maxX {
                    // 错开整数格，免得正好落在两段的分界线上。
                    let point = CGPoint(x: x + 0.37, y: y + 0.61)
                    if pathA.contains(point) && pathB.contains(point) { overlap += 1 }
                    x += 1
                }
                y += 1
            }
            check(overlap == 0, "\(skin.rawValue) \(a.rawValue) 与 \(b.rawValue) 键面不重叠（重叠取样点 \(overlap)）")
        }
    }

    // 飞智标志：键形盖住描边的全部暗像素，并向两侧伸过旧椭圆的两翼。
    if let emblem = GamepadKeyShapes.key(.guide, for: .direwolf4), let pixels = artworkPixels("direwolf4-reference") {
        let path = imagePointsPath(emblem)
        var dark = 0, covered = 0
        for y in 36..<78 {
            for x in 220..<270 where pixels.luminance[y * pixels.width + x] < 0.80 {
                dark += 1
                if path.contains(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)) { covered += 1 }
            }
        }
        check(dark > 300 && Double(covered) / Double(dark) > 0.97, "飞智标志的描边全部落在 Logo 键形里（\(covered)/\(dark)）")
        let box = emblem.bounds
        check(box.minX < 228 && box.maxX > 262, "Logo 键形盖到两翼的尖端（x \(box.minX)…\(box.maxX)）")
        check(path.contains(CGPoint(x: 227, y: 45)) && path.contains(CGPoint(x: 261, y: 46)) &&
              !path.contains(CGPoint(x: 210, y: 55)) && !path.contains(CGPoint(x: 282, y: 55)), "Logo 键形盖住两翼、不越到键外")
    } else {
        check(false, "冰原狼 4 的 Logo 键形与素材可读取")
    }

    // 斜向小键：胶囊沿按键的长轴，倾斜约 43°；键形外的近邻点不在键形里。
    for (region, sign) in [(GamepadArtworkRegion.back, 1.0), (.start, -1.0)] {
        guard let shape = GamepadKeyShapes.key(region, for: .direwolf4) else { check(false, "冰原狼 4 斜向小键有键形"); continue }
        let path = imagePointsPath(shape), points = shapePoints(shape), centre = centroid(points)
        let along = CGPoint(x: cos(sign * 43 * .pi / 180), y: sin(sign * 43 * .pi / 180))
        let across = CGPoint(x: -along.y, y: along.x)
        let onAxis = (-12...12).allSatisfy { t in path.contains(CGPoint(x: centre.x + along.x * CGFloat(t), y: centre.y + along.y * CGFloat(t))) }
        let inside = (-4...4).allSatisfy { t in path.contains(CGPoint(x: centre.x + across.x * CGFloat(t), y: centre.y + across.y * CGFloat(t))) }
        let outside = (-12...12).filter { abs($0) >= 9 }.allSatisfy { t in !path.contains(CGPoint(x: centre.x + across.x * CGFloat(t), y: centre.y + across.y * CGFloat(t))) }
        check(onAxis, "\(region.rawValue) 小键的键形沿按键长轴覆盖 ±12 像素")
        check(inside && outside, "\(region.rawValue) 小键的键形宽约 13 像素：中轴两侧 4 像素在内、9 像素起在外")
        // 旧的横向框是个摆正的圆角方块：它的四个角落在倾斜按键的外面，新键形不再盖到那里。
        let old = GamepadArtworkCatalog.spec(for: .direwolf4).regions[region]!
        let corners = [CGPoint(x: old.minX + 3, y: old.minY + 3), CGPoint(x: old.maxX - 3, y: old.minY + 3),
                       CGPoint(x: old.minX + 3, y: old.maxY - 3), CGPoint(x: old.maxX - 3, y: old.maxY - 3)]
        check(corners.filter { !path.contains($0) }.count >= 2, "\(region.rawValue) 小键的键形沿按键倾斜，旧横向框至少两个角落在键外")
    }

    // Xbox 中央键：圆形键帽，半径按暗缝量的 37.7。
    if let guide = GamepadKeyShapes.key(.guide, for: .xboxSeries) {
        let box = guide.bounds
        check(abs(box.midX - 511.1) < 0.6 && abs(box.midY - 117.6) < 0.6 && abs(box.width - 75.4) < 0.6 && abs(box.height - 75.4) < 0.6,
              "Xbox 中央键键形是量出来的圆（中心 \(box.midX), \(box.midY)，直径 \(box.width)）")
        let old = GamepadArtworkCatalog.spec(for: .xboxSeries).regions[.guide]!
        check(box.width < old.width - 8, "Xbox 中央键键形收进键帽，比旧的 90 像素框小")
    } else { check(false, "Xbox 中央键有键形") }

    // Xbox 扳机：缝线落在触发器暗面与肩键亮面的交界上，弧面不伸到肩键上。
    if let pixels = artworkPixels("xbox-series") {
        for (region, x0, x1) in [(GamepadArtworkRegion.triggerL, 215.0, 332.0), (.triggerR, 692.0, 809.0)] {
            guard case .band(let seam)? = GamepadKeyShapes.trigger(region, for: .xboxSeries) else {
                check(false, "\(region.rawValue) 是沿缝裁出的弧面")
                continue
            }
            func expected(_ x: Double) -> Double {
                for (a, b) in zip(seam, seam.dropFirst()) where x >= a.x && x <= b.x { return a.y + (b.y - a.y) * (x - a.x) / (b.x - a.x) }
                return x < seam[0].x ? seam[0].y : seam[seam.count - 1].y
            }
            var columns = 0, onSeam = 0
            var missed = [Int]()
            var x = x0
            while x <= x1 {
                let y = expected(x)
                let column = Int(x)
                let above = (1...4).map { pixels.luminance[Int(y - Double($0)) * pixels.width + column] }.reduce(0, +) / 4
                let below = (1...4).map { pixels.luminance[Int(y + Double($0)) * pixels.width + column] }.reduce(0, +) / 4
                columns += 1
                if below - above > 0.04 { onSeam += 1 } else { missed.append(Int(x)) }
                x += 1
            }
            check(Double(onSeam) / Double(columns) > 0.9, "\(region.rawValue) 缝线上暗下亮，落在触发器与肩键的交界（\(onSeam)/\(columns) 列，未命中的 x：\(missed.map(String.init).joined(separator: " "))）")
            check(seam.allSatisfy { $0.x >= x0 - 10 && $0.x <= x1 + 10 }, "\(region.rawValue) 弧面只在扳机露出的那一段")
        }
    } else { check(false, "xbox-series 素材可读取") }
}

// MARK: - 渲染：真实的手柄图层，离屏合成后取样

private struct Capture {
    let width: Int
    let height: Int
    let scale: CGFloat
    let spec: GamepadArtworkSpec
    /// 手柄图容器在宿主视图里的位置（宿主视图原点在左上角）。
    let container: CGRect
    /// 每个素材像素占多少点：把「键外多远」从点换算成像素。
    var pointsPerPixel: CGFloat { min(container.width / spec.referenceSize.width, container.height / spec.referenceSize.height) }
    let red: [UInt8], green: [UInt8], blue: [UInt8]

    private func index(x: Double, y: Double) -> Int? {
        let point = spec.displayPoint(CGPoint(x: x, y: y), in: container.size)
        let px = Int((container.minX + point.x) * scale), py = Int((container.minY + point.y) * scale)
        guard px >= 0, py >= 0, px < width, py < height else { return nil }
        return py * width + px
    }

    /// 原图像素位置处的 (蓝 − 红)：强调色叠加后它升高。
    func blueness(x: Double, y: Double) -> Int {
        guard let i = index(x: x, y: y) else { return 0 }
        return Int(blue[i]) - Int(red[i])
    }

    func luminance(x: Double, y: Double) -> Int {
        guard let i = index(x: x, y: y) else { return 0 }
        return (Int(red[i]) * 299 + Int(green[i]) * 587 + Int(blue[i]) * 114) / 1000
    }
}

private enum KeyFeedbackReview {
    static var directory: URL? {
        ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_RENDER_REVIEW"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static let points = CGSize(width: 520, height: 332)
    static let scale: CGFloat = 2

    /// USB 页用的同一个 GamepadArtworkOverlay（手柄图 + 下方肩键标签），离屏合成，与屏幕上的
    /// 层级一致：底色 → 三维摇杆场景（SceneKit 各自离屏渲染）→ SwiftUI 层（按键高亮）。
    /// 不开可见窗口，按 2 倍分辨率出图。
    @MainActor
    static func capture(skin: GamepadSkin, state: GamepadElementState, background: NSColor, name: String) -> Capture? {
        let spec = GamepadArtworkCatalog.spec(for: skin)
        let help = GamepadArtworkHelp(button: { _ in nil }, trigger: { _, _ in nil }, stick: { _, _, _ in "" }, dpad: "")
        let overlay = GamepadArtworkOverlay(spec: spec, layout: GamepadLayout.layout(for: skin), state: state, help: help, skin: skin)
        let host = NSHostingView(rootView: overlay.frame(width: points.width, height: points.height))
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: points.width, height: points.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()

        // 两个三维摇杆场景视图都铺满手柄图容器，所以它们在宿主视图里的位置就是容器本身。
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let scenes = descendants(host).compactMap { $0 as? ThumbstickSceneView }
        let container = scenes.first.map { $0.convert($0.bounds, to: host) } ?? CGRect(origin: .zero, size: points)

        let width = Int(points.width * scale), height = Int(points.height * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // 之后都按点作图（左下角为原点），由上下文放大到 2 倍。
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(background.cgColor)
        context.fill(CGRect(origin: .zero, size: points))
        // 宿主视图原点在左上角、上下文原点在左下角：纵坐标翻过来。
        for scene in scenes {
            let snapshot = scene.snapshot()
            guard let image = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  image.width > 0, image.height > 0 else { continue }
            let frame = scene.convert(scene.bounds, to: host)
            context.draw(image, in: CGRect(x: frame.minX, y: points.height - frame.maxY, width: frame.width, height: frame.height))
        }
        // SwiftUI 层叠在最上面。
        let layer = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32)!
        layer.size = points
        host.cacheDisplay(in: host.bounds, to: layer)
        if let image = layer.cgImage { context.draw(image, in: CGRect(origin: .zero, size: points)) }

        guard let image = context.makeImage(), let data = context.data else { return nil }
        if let directory, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? png.write(to: directory.appendingPathComponent("\(skin.rawValue)-\(name).png"))
            // 供看图的人对照：出图尺寸，以及手柄图容器在图里的位置（点，左上角为原点）。
            try? "capture \(width)x\(height) px at \(Int(scale))x\nartwork container in points, origin top-left: \(container)\n"
                .write(to: directory.appendingPathComponent("layout-\(skin.rawValue).txt"), atomically: true, encoding: .utf8)
        }
        // 位图缓冲第 0 行就是顶行，直接读。
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var red = [UInt8](repeating: 0, count: width * height), green = red, blue = red
        for index in 0..<(width * height) {
            red[index] = bytes[index * 4]; green[index] = bytes[index * 4 + 1]; blue[index] = bytes[index * 4 + 2]
        }
        return Capture(width: width, height: height, scale: scale, spec: spec, container: container, red: red, green: green, blue: blue)
    }
}

/// 键面内部的取样点：各顶点朝质心收进若干像素，避开描边；最多取 12 个。
private func innerPoints(_ shape: GamepadKeyShape, inset: CGFloat = 2.5) -> [CGPoint] {
    let points = shapePoints(shape)
    guard points.count > 2 else { return [] }
    let centre = centroid(points)
    let stride = max(1, points.count / 12)
    return Swift.stride(from: 0, to: points.count, by: stride).map { index in
        let vertex = points[index]
        let dx = centre.x - vertex.x, dy = centre.y - vertex.y
        let length = max(inset, hypot(dx, dy))
        return CGPoint(x: vertex.x + dx / length * inset, y: vertex.y + dy / length * inset)
    }
}

/// 键面外部的取样点：在轮廓的每条长边（超过 6 像素）中点，沿这条边的外法线推出 `beyond` 像素。
/// 只用长边，避开描出来的 1 像素台阶。
private func outerPoints(_ shape: GamepadKeyShape, beyond: CGFloat) -> [CGPoint] {
    let points = shapePoints(shape)
    guard points.count > 2 else { return [] }
    var outline = Path()
    outline.addLines(points)
    outline.closeSubpath()
    let centre = centroid(points)
    var result = [CGPoint]()
    for index in points.indices {
        let a = points[index], b = points[(index + 1) % points.count]
        let dx = b.x - a.x, dy = b.y - a.y, length = hypot(dx, dy)
        guard length > 6 else { continue }
        var normal = CGPoint(x: dy / length, y: -dx / length)
        let middle = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        if normal.x * (middle.x - centre.x) + normal.y * (middle.y - centre.y) < 0 { normal = CGPoint(x: -normal.x, y: -normal.y) }
        let point = CGPoint(x: middle.x + normal.x * beyond, y: middle.y + normal.y * beyond)
        if !outline.contains(point) { result.append(point) }
    }
    return result
}

/// 描边和辉光之外的距离（像素）：描边 1.5 点 + 辉光半径 5 点的两倍多，再留 2 点余量。
private func clearOfGlow(_ capture: Capture?) -> CGFloat { 16 / (capture?.pointsPerPixel ?? 1) + 1 }

@MainActor
private func keyFeedbackRenderTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    NSApplication.shared.finishLaunching()
    let previousPolicy = NSApplication.shared.activationPolicy()
    NSApplication.shared.setActivationPolicy(.accessory)
    defer { NSApplication.shared.setActivationPolicy(previousPolicy) }

    // 界面深灰底与浅色底：外轮廓的白边在这两种底色上都要看。
    let dark = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
    let light = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1)
    func capture(_ skin: GamepadSkin, _ state: GamepadElementState, _ name: String, background: NSColor? = nil) -> Capture? {
        KeyFeedbackReview.capture(skin: skin, state: state, background: background ?? dark, name: name)
    }
    func pressed(dpad: Set<GamepadDirection> = [], back: Bool = false, start: Bool = false, guide: Bool = false,
                 extras: [GamepadExtra: Bool] = [:], triggerL: Float? = nil, triggerR: Float? = nil) -> GamepadElementState {
        var state = GamepadElementState.neutral
        state.dpad = dpad
        state.back = back; state.start = start; state.guide = guide
        state.extras = extras
        if let triggerL { state.triggerL = GamepadTriggerState(pressed: true, depth: triggerL) }
        if let triggerR { state.triggerR = GamepadTriggerState(pressed: true, depth: triggerR) }
        return state
    }
    func lit(_ shot: Capture?, _ idle: Capture?, _ x: Double, _ y: Double) -> Int {
        guard let shot, let idle else { return 0 }
        return shot.blueness(x: x, y: y) - idle.blueness(x: x, y: y)
    }
    func lit(_ shot: Capture?, _ idle: Capture?, _ point: CGPoint) -> Int { lit(shot, idle, point.x, point.y) }
    /// 按下后键面内部的取样点都亮。
    func allLit(_ shot: Capture?, _ idle: Capture?, _ shape: GamepadKeyShape, minimum: Int = 40) -> Int {
        innerPoints(shape).map { lit(shot, idle, $0) }.min() ?? 0
    }
    /// 没按下时键面内部的取样点、以及键外的取样点都不亮。
    func allDark(_ shot: Capture?, _ idle: Capture?, _ points: [CGPoint]) -> Int {
        points.map { lit(shot, idle, $0) }.max() ?? 0
    }

    // 方向键：按哪个方向，只有那一段键面亮，其余三段不亮；键面外不亮。
    for (skin, direction, name) in [
        (GamepadSkin.direwolf4, GamepadDirection.up, "dpad-up"), (.direwolf4, .right, "dpad-right"),
        (.direwolf4, .down, "dpad-down"), (.direwolf4, .left, "dpad-left"),
        (.xboxSeries, .up, "dpad-up"), (.xboxSeries, .right, "dpad-right"), (.xboxSeries, .down, "dpad-down"), (.xboxSeries, .left, "dpad-left"),
        (.dualshock4, .up, "dpad-up"), (.dualshock4, .left, "dpad-left"),
        (.dualsense, .up, "dpad-up"), (.dualsense, .right, "dpad-right"),
        (.f310, .up, "dpad-up"), (.f310, .down, "dpad-down")] as [(GamepadSkin, GamepadDirection, String)] {
        guard let shape = GamepadKeyShapes.dpad(direction, for: skin) else { check(false, "\(skin.rawValue) \(direction.rawValue) 有键形"); continue }
        let idle = capture(skin, .neutral, "idle")
        let shot = capture(skin, pressed(dpad: [direction]), name)
        let on = allLit(shot, idle, shape)
        // 其余三段取各自的质心（离分界线远，不吃到相邻段描边的辉光）。
        let others = [GamepadDirection.up, .right, .down, .left].filter { $0 != direction }
            .compactMap { GamepadKeyShapes.dpad($0, for: skin).map { centroid($0.points) } }
        let othersMax = allDark(shot, idle, others)
        let outer = outerPoints(shape, beyond: clearOfGlow(idle))
        let outerMax = allDark(shot, idle, outer)
        check(on > 40, "\(skin.rawValue) 按 \(direction.rawValue)：这一段键面亮起（最弱处 Δ蓝红 \(on)）")
        check(othersMax < 12, "\(skin.rawValue) 按 \(direction.rawValue)：其余三段不亮（Δ蓝红 \(othersMax)）")
        check(outerMax < 12, "\(skin.rawValue) 按 \(direction.rawValue)：键外不亮（Δ蓝红 \(outerMax)）")
        if skin == .direwolf4, direction == .up {
            check(allDark(idle, idle, innerPoints(shape)) < 12, "冰原狼 4 松开时不亮")
        }
    }
    // 斜按：相邻两段都亮，另外两段不亮。
    for skin in [GamepadSkin.direwolf4, .xboxSeries] {
        let idle = capture(skin, .neutral, "idle")
        let shot = capture(skin, pressed(dpad: [.up, .right]), "dpad-up-right")
        let up = GamepadKeyShapes.dpad(.up, for: skin)!, right = GamepadKeyShapes.dpad(.right, for: skin)!
        let others = [GamepadDirection.down, .left].map { centroid(GamepadKeyShapes.dpad($0, for: skin)!.points) }
        check(allLit(shot, idle, up) > 40 && allLit(shot, idle, right) > 40 && allDark(shot, idle, others) < 12,
              "\(skin.rawValue) 斜按右上：两段都亮，左、下不亮")
    }

    // 冰原狼 4：Logo 沿标志轮廓（两翼在内）；斜向小键贴着键面。
    let direwolfIdle = capture(.direwolf4, .neutral, "idle")
    let emblem = GamepadKeyShapes.key(.guide, for: .direwolf4)!
    let direwolfGuide = capture(.direwolf4, pressed(guide: true), "guide")
    check(allLit(direwolfGuide, direwolfIdle, emblem) > 40, "冰原狼 4 Logo：标志轮廓内都亮（含两翼）")
    check(allDark(direwolfGuide, direwolfIdle, outerPoints(emblem, beyond: clearOfGlow(direwolfIdle))) < 12, "冰原狼 4 Logo：轮廓外不亮")
    for (region, name) in [(GamepadArtworkRegion.back, "back"), (.start, "start")] {
        let shape = GamepadKeyShapes.key(region, for: .direwolf4)!
        let shot = capture(.direwolf4, pressed(back: region == .back, start: region == .start), name)
        check(allLit(shot, direwolfIdle, shape) > 40, "冰原狼 4 \(name) 小键：沿倾斜的键面亮起")
        check(allDark(shot, direwolfIdle, outerPoints(shape, beyond: clearOfGlow(direwolfIdle))) < 12, "冰原狼 4 \(name) 小键：键外不亮")
    }

    // Xbox：中央键贴着圆形键帽；Share 只亮胶囊；扳机只亮露出的弧面，亮度随行程。
    let xboxIdle = capture(.xboxSeries, .neutral, "idle-dark")
    _ = capture(.xboxSeries, .neutral, "idle-light", background: light)
    let xboxGuide = GamepadKeyShapes.key(.guide, for: .xboxSeries)!
    let guideShot = capture(.xboxSeries, pressed(guide: true), "guide")
    check(allLit(guideShot, xboxIdle, xboxGuide) > 40 && allDark(guideShot, xboxIdle, outerPoints(xboxGuide, beyond: clearOfGlow(xboxIdle))) < 12,
          "Xbox 中央键：亮到圆形键帽的边，键帽外不亮")
    let share = GamepadKeyShapes.key(.share, for: .xboxSeries)!
    let shareShot = capture(.xboxSeries, pressed(extras: [.share: true]), "share")
    check(allLit(shareShot, xboxIdle, share) > 40 && allDark(shareShot, xboxIdle, outerPoints(share, beyond: clearOfGlow(xboxIdle))) < 12, "Xbox Share：只亮胶囊本身")
    for region in [GamepadArtworkRegion.back, .start] {
        let shape = GamepadKeyShapes.key(region, for: .xboxSeries)!
        let shot = capture(.xboxSeries, pressed(back: region == .back, start: region == .start), region == .back ? "back" : "start")
        check(allLit(shot, xboxIdle, shape) > 40 && allDark(shot, xboxIdle, outerPoints(shape, beyond: clearOfGlow(xboxIdle))) < 12,
              "Xbox \(region == .back ? "View" : "Menu")：亮到圆形键帽的边，键外不亮")
    }
    let half = capture(.xboxSeries, pressed(triggerL: 0.5), "trigger-l-half")
    let full = capture(.xboxSeries, pressed(triggerL: 1.0), "trigger-l-full")
    let right = capture(.xboxSeries, pressed(triggerR: 1.0), "trigger-r-full")
    let halfTint = lit(half, xboxIdle, 262, 44), fullTint = lit(full, xboxIdle, 262, 44)
    check(halfTint > 40 && fullTint > halfTint + halfTint / 5, "Xbox 扳机：亮度跟随行程（半按 Δ\(halfTint)，全按 Δ\(fullTint)）")
    check(lit(full, xboxIdle, 322, 40) > 40 && lit(full, xboxIdle, 240, 58) > 25, "Xbox 左扳机：弧面从左到右都亮")
    check(lit(full, xboxIdle, 262, 72) < 12 && lit(full, xboxIdle, 300, 66) < 12, "Xbox 左扳机：肩键上不亮")
    check(lit(full, xboxIdle, 215, 36) < 12 && lit(full, xboxIdle, 250, 22) < 12, "Xbox 左扳机：手柄外不亮")
    check(lit(right, xboxIdle, 760, 44) > 40 && lit(right, xboxIdle, 262, 44) < 12, "Xbox 右扳机全按：只亮右侧弧面")

    // PS4：Share / Options 是竖着的胶囊。
    let ps4Idle = capture(.dualshock4, .neutral, "idle")
    for (region, name) in [(GamepadArtworkRegion.back, "back"), (.start, "start")] {
        let shape = GamepadKeyShapes.key(region, for: .dualshock4)!
        let shot = capture(.dualshock4, pressed(back: region == .back, start: region == .start), name)
        check(allLit(shot, ps4Idle, shape) > 40 && allDark(shot, ps4Idle, outerPoints(shape, beyond: clearOfGlow(ps4Idle))) < 12, "PS4 \(name) 键：胶囊上下端都亮，键外不亮")
    }
    // PS5：PS 键亮的是 Logo 下方的长条键；扳机只亮顶角的黑色扳机件。
    let ps5Idle = capture(.dualsense, .neutral, "idle")
    let psButton = GamepadKeyShapes.key(.guide, for: .dualsense)!
    let ps5Guide = capture(.dualsense, pressed(guide: true), "guide")
    check(allLit(ps5Guide, ps5Idle, psButton) > 40 && lit(ps5Guide, ps5Idle, 595, 395) < 12, "PS5 PS 键：亮 Logo 下方的长条键，不亮 Logo")
    let ps5Trigger = capture(.dualsense, pressed(triggerR: 0.5), "trigger-r-half")
    check(lit(ps5Trigger, ps5Idle, 958, 38) > 40 && lit(ps5Trigger, ps5Idle, 958, 95) < 12, "PS5 右扳机：只亮顶角的黑色扳机件")
    let touchpad = GamepadKeyShapes.key(.touchpad, for: .dualsense)!
    let ps5Touch = capture(.dualsense, pressed(extras: [.touchpad: true]), "touchpad")
    check(allLit(ps5Touch, ps5Idle, touchpad, minimum: 30) > 25 && lit(ps5Touch, ps5Idle, 300, 150) < 12, "PS5 触控板：亮到触控板边缘，板外不亮")
    // F310：罗技键与三颗小键。
    let f310Idle = capture(.f310, .neutral, "idle")
    let logitech = GamepadKeyShapes.key(.guide, for: .f310)!
    let f310Guide = capture(.f310, pressed(guide: true), "guide")
    check(allLit(f310Guide, f310Idle, logitech) > 40 && allDark(f310Guide, f310Idle, outerPoints(logitech, beyond: clearOfGlow(f310Idle))) < 12, "F310 罗技键：亮到键面边缘，键外不亮")
    let f310Back = GamepadKeyShapes.key(.back, for: .f310)!
    let f310BackShot = capture(.f310, pressed(back: true), "back")
    check(allLit(f310BackShot, f310Idle, f310Back) > 40 && allDark(f310BackShot, f310Idle, outerPoints(f310Back, beyond: clearOfGlow(f310Idle))) < 12, "F310 Back 键：只亮胶囊本身")
}
