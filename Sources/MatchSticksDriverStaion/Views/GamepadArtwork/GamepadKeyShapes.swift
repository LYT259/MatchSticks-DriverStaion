import SwiftUI
import DSCore

// 按键按下时的反馈形状：各款手柄按素材里真实的键面来画，不再用同一个方框或椭圆。
//
// 坐标都是素材原图的像素（左上角为原点，x 向右、y 向下），显示时经与
// `GamepadArtworkSpec.region(_:in:)` 相同的 aspect-fit 变换落到手柄图上。
// 数值全部由 `scripts/calibrate-gamepad-keys.swift` 从素材像素量出（区域生长、射线找边、暗缝
// 定圆、沿缝描线），不要手改；替换任何一张素材后重跑脚本并更新这里。

extension GamepadArtworkSpec {
    /// aspect-fit 的缩放与原点：显示点 = 原点 + 原图像素 × 缩放。
    fileprivate func placement(in size: CGSize) -> (scale: CGFloat, origin: CGPoint) {
        let scale = min(size.width / referenceSize.width, size.height / referenceSize.height)
        return (scale, CGPoint(x: (size.width - referenceSize.width * scale) / 2,
                               y: (size.height - referenceSize.height * scale) / 2))
    }

    /// 原图像素点 → 容器坐标。
    func displayPoint(_ point: CGPoint, in size: CGSize) -> CGPoint {
        let placement = placement(in: size)
        return CGPoint(x: placement.origin.x + point.x * placement.scale,
                       y: placement.origin.y + point.y * placement.scale)
    }

    /// 原图按显示尺寸摆好后的 frame（透明通道遮罩用）。
    func displayFrame(in size: CGSize) -> CGRect {
        let placement = placement(in: size)
        return CGRect(x: placement.origin.x, y: placement.origin.y,
                      width: referenceSize.width * placement.scale, height: referenceSize.height * placement.scale)
    }
}

/// "x,y x,y …" → 顶点列表。
private func pts(_ text: String) -> [CGPoint] {
    text.split(separator: " ").map { pair in
        let values = pair.split(separator: ",").compactMap { Double($0) }
        return CGPoint(x: values.count > 0 ? values[0] : 0, y: values.count > 1 ? values[1] : 0)
    }
}

/// 一个键在原图里的真实键形。
enum GamepadKeyShape {
    /// 沿键面轮廓描出的闭合多边形。
    case polygon([CGPoint])
    /// 圆或椭圆键帽。
    case ellipse(CGRect)

    /// 画出来的轮廓：描出来的折线顶点都落在真实的拐角上，切角一遍把拐角抹圆；胶囊、圆角矩形和
    /// 扇形本来就是密折线，切角只是让它们更顺。
    var points: [CGPoint] {
        switch self {
        case .ellipse(let rect):
            return (0..<48).map { step in
                let angle = Double(step) * 2 * Double.pi / 48
                return CGPoint(x: rect.midX + rect.width / 2 * CGFloat(cos(angle)),
                               y: rect.midY + rect.height / 2 * CGFloat(sin(angle)))
            }
        case .polygon(let points):
            return Self.chaikin(points)
        }
    }

    /// 顶点的外接矩形（原图像素）。
    var bounds: CGRect {
        let xs = points.map(\.x), ys = points.map(\.y)
        let minX = xs.min() ?? 0, minY = ys.min() ?? 0
        return CGRect(x: minX, y: minY, width: (xs.max() ?? 0) - minX, height: (ys.max() ?? 0) - minY)
    }

    /// Chaikin 切角：每条边用 1/4、3/4 两点代替，顶点数翻倍，轮廓位置不变。
    private static func chaikin(_ points: [CGPoint]) -> [CGPoint] {
        var result = [CGPoint]()
        for index in points.indices {
            let a = points[index], b = points[(index + 1) % points.count]
            result.append(CGPoint(x: a.x * 0.75 + b.x * 0.25, y: a.y * 0.75 + b.y * 0.25))
            result.append(CGPoint(x: a.x * 0.25 + b.x * 0.75, y: a.y * 0.25 + b.y * 0.75))
        }
        return result
    }

    /// 胶囊（两端半圆的长条键）：中心、长轴与 x 轴的夹角（度，顺时针为正）、总长、直径。
    static func capsule(centre: CGPoint, angleDegrees: Double, length: Double, thickness: Double) -> GamepadKeyShape {
        let angle = angleDegrees * .pi / 180
        let ux = CGPoint(x: cos(angle), y: sin(angle)), uy = CGPoint(x: -sin(angle), y: cos(angle))
        let radius = thickness / 2, half = max(0, (length - thickness) / 2)
        func rim(_ centre: CGPoint, _ from: Double, _ to: Double) -> [CGPoint] {
            (0...12).map { step in
                let t = from + (to - from) * Double(step) / 12
                return CGPoint(x: centre.x + (ux.x * cos(t) + uy.x * sin(t)) * radius,
                               y: centre.y + (ux.y * cos(t) + uy.y * sin(t)) * radius)
            }
        }
        let far = CGPoint(x: centre.x + ux.x * half, y: centre.y + ux.y * half)
        let near = CGPoint(x: centre.x - ux.x * half, y: centre.y - ux.y * half)
        return .polygon(Array(rim(far, .pi / 2, -.pi / 2) + rim(near, -.pi / 2, -3 * .pi / 2).dropFirst()))
    }

    /// 圆角矩形（圆角取到高度一半就是横放的胶囊）。
    static func roundedRect(_ rect: CGRect, radius: CGFloat) -> GamepadKeyShape {
        let radius = min(radius, rect.width / 2, rect.height / 2)
        let corners: [(CGPoint, Double)] = [(CGPoint(x: rect.maxX - radius, y: rect.minY + radius), -.pi / 2),
                                            (CGPoint(x: rect.maxX - radius, y: rect.maxY - radius), 0),
                                            (CGPoint(x: rect.minX + radius, y: rect.maxY - radius), .pi / 2),
                                            (CGPoint(x: rect.minX + radius, y: rect.minY + radius), .pi)]
        return .polygon(corners.flatMap { centre, start in
            (0...4).map { step in
                let t = start + Double(step) / 4 * (.pi / 2)
                return CGPoint(x: centre.x + radius * CGFloat(cos(t)), y: centre.y + radius * CGFloat(sin(t)))
            }
        })
    }

    /// 绕一点旋转（弧度，顺时针为正）。
    static func rotated(_ shape: GamepadKeyShape, about centre: CGPoint, by angle: Double) -> GamepadKeyShape {
        guard case .polygon(let points) = shape else { return shape }
        return .polygon(points.map { point in
            let dx = point.x - centre.x, dy = point.y - centre.y
            return CGPoint(x: centre.x + dx * CGFloat(cos(angle)) - dy * CGFloat(sin(angle)),
                           y: centre.y + dx * CGFloat(sin(angle)) + dy * CGFloat(cos(angle)))
        })
    }

    /// 落到容器坐标后的路径。
    func path(spec: GamepadArtworkSpec, in size: CGSize) -> Path {
        var path = Path()
        let points = points.map { spec.displayPoint($0, in: size) }
        guard let first = points.first else { return path }
        path.move(to: first)
        for point in points.dropFirst() { path.addLine(to: point) }
        path.closeSubpath()
        return path
    }
}

// MARK: - 各款键形（原图像素）

enum GamepadKeyShapes {

    /// 扳机在正面视图里看得见的那一部分。
    enum Trigger {
        /// 露出肩键的一道弧面：`seam` 是它与下方肩键的交界线（从左到右），上沿是手柄轮廓，
        /// 由素材的透明通道裁切，反馈不会浮到手柄外面。
        case band(seam: [CGPoint])
        /// 一整块看得见的实体（黑色扳机件、肩键），直接描边。
        case face([CGPoint])
    }

    // MARK: 方向键

    static func dpad(_ direction: GamepadDirection, for skin: GamepadSkin) -> GamepadKeyShape? {
        switch skin {
        case .direwolf4, .dualshock4, .f310, .generic:
            return dpadArts[skin == .generic ? .f310 : skin]?[direction].map(GamepadKeyShape.polygon)
        case .dualsense:
            // 四颗键同形：上面那颗描出来，其余三颗绕方向键中心顺时针转 90° 的整数倍得到。
            let quarterTurns: Double
            switch direction {
            case .up: quarterTurns = 0
            case .right: quarterTurns = 1
            case .down: quarterTurns = 2
            case .left: quarterTurns = 3
            }
            return .rotated(.polygon(dualsenseUpperButton), about: CGPoint(x: 234, y: 225), by: quarterTurns * .pi / 2)
        case .xboxSeries:
            return xboxPetal(direction)
        case .extreme3DPro:
            return nil   // 飞行摇杆的帽子键由 FlightStickScene 自己画
        }
    }

    private static let dpadArts: [GamepadSkin: [GamepadDirection: [CGPoint]]] = [
        // 十字形整体键：上臂上窄下宽，左右臂外端圆头，下臂圆底；中间的 hub 不属于任何方向。
        .direwolf4: [
            .up: pts("189.7,127.4 198.2,130.8 204.2,139.8 207.5,142.5 212.2,143.8 220.4,152.7 152.6,152.7 175.3,129.3"),
            .down: pts("219.4,184.4 200.2,202.2 189,207 180.1,206.9 170.3,202.7 152.8,186.1"),
            .left: pts("169.5,153.5 169.5,183.5 151.4,183.6 143.1,170.9 143.1,164.1 146.3,156.3 152,154"),
            // 右臂：靠 hub 的一侧有一条斜向的亮棱，键面以 hub 的右上角为界补齐。
            .right: pts("202,153 221.9,153.8 227.7,162.3 227.5,171.5 218.9,183.9 202.7,183.6"),
        ],
        // 四颗独立按键：圆角方形，朝中心的一侧收成尖。
        .dualshock4: [
            .up: pts("201.1,131 199.4,149.4 185.3,163.5 176.6,164.5 166.2,156.6 160,147.1 156.5,116.9 157.7,113.1 163.6,108.4 170.8,106.4 184.3,106 194.4,107.7 200,112"),
            .down: pts("205.9,232 206.5,242.6 204,249.6 197.8,253.9 190.9,256 167.6,255.2 157.3,250.2 153.2,243.5 154.1,228.5 158.8,215 168.7,202.4 176.3,196.7 181,195.8 185.6,196.9 195.9,206.3"),
            .left: pts("165.6,181 161.9,189.5 146.9,203 139.7,204.4 130,202.6 119.9,205.3 113,203.1 108.4,197.5 103.3,177.5 107,163.3 109.1,160.1 119.6,155.9 132.8,159.8 145.4,160.9 152.6,163.6"),
            .right: pts("255.1,181 254.5,189.9 251.5,199.5 247,205.3 240,207 219,205.2 211.9,202.1 199,190.1 195,181 198.7,171.8 215.1,157.7 222.4,155.4 240.1,154.3 247.2,156.3 249.7,159.2"),
        ],
        // 黑色十字：竖条上宽下窄，横条较短；中央的 hub 不属于任何方向。
        .f310: [
            .up: pts("164,191 198,191 202,195 202,225 160,225 160,195"),
            .down: pts("172,250 172,283 176,287 197,287 201,283 201,250"),
            .left: pts("160,225 160,250 140,250 135,247 135,228 140,225"),
            .right: pts("202,225 228,225 232,228 232,247 228,250 202,250"),
        ],
    ]

    /// DualSense 上面那颗方向键（射线找边）：外端宽、朝中心收窄、两侧略凹。
    private static let dualsenseUpperButton = pts("263.8,172 260.1,187.1 254.2,198.3 243.8,208.7 234,212.3 224.4,207.7 209.3,191 206.9,183.2 205.6,160.2 208.6,152.5 211.4,149.4 218.9,145.9 234,144.4 249.3,145.5 257.3,148.7")

    /// Xbox Series 的方向键：圆盘（暗缝定圆）里一个十字形抬起面。竖条 x 358.5…409.5、
    /// 横条 y 350…400 是沿亮度台阶量的。按哪个方向就亮哪一段：外端沿盘缘的圆弧，内端是
    /// 过圆心的直线，所以斜按时相邻两段都亮、中间不重叠。
    private static let xboxDisc = CGPoint(x: 383.8, y: 373.9)
    private static let xboxDiscRadius: CGFloat = 75.4
    private static let xboxBar = (vertical: 358.5...409.5, horizontal: 350.0...400.0)

    private static func xboxPetal(_ direction: GamepadDirection) -> GamepadKeyShape {
        let centre = xboxDisc, radius = xboxDiscRadius
        let alongAxis = direction == .up || direction == .down   // 竖条的一段
        let bar = alongAxis ? xboxBar.vertical : xboxBar.horizontal
        let sign: CGFloat = (direction == .up || direction == .left) ? -1 : 1
        // v 横跨这条条（竖条用 x、横条用 y），u 沿按下方向向外。
        func display(_ v: CGFloat, _ u: CGFloat) -> CGPoint {
            alongAxis ? CGPoint(x: v, y: centre.y + sign * u) : CGPoint(x: centre.x + sign * u, y: v)
        }
        func reach(_ v: CGFloat) -> CGFloat {
            let across = v - (alongAxis ? centre.x : centre.y)
            return (radius * radius - across * across).squareRoot()
        }
        // 以圆心为顶点、张角 90° 的扇区截在十字里：外端沿盘缘的圆弧，两侧是竖条（或横条）的边，
        // 内端是两条过圆心的对角线。四段恰好铺满十字、互不重叠，斜按时相邻两段都看得清。
        var points = [centre]
        points.append(display(bar.lowerBound, -(bar.lowerBound - (alongAxis ? centre.x : centre.y))))
        points.append(display(bar.lowerBound, reach(bar.lowerBound)))
        for step in 1..<24 {
            let v = bar.lowerBound + (bar.upperBound - bar.lowerBound) * CGFloat(step) / 24
            points.append(display(v, reach(v)))
        }
        points.append(display(bar.upperBound, reach(bar.upperBound)))
        points.append(display(bar.upperBound, bar.upperBound - (alongAxis ? centre.x : centre.y)))
        return .polygon(points)
    }

    // MARK: 其他键

    /// 有真实键形的键；返回 nil 的沿用标定框里的方框 / 椭圆。
    static func key(_ region: GamepadArtworkRegion, for skin: GamepadSkin) -> GamepadKeyShape? {
        keys[skin == .generic ? .f310 : skin]?[region]
    }

    private static let keys: [GamepadSkin: [GamepadArtworkRegion: GamepadKeyShape]] = [
        .direwolf4: [
            // 两颗斜向小键：胶囊，倾斜约 43°。
            .back: .capsule(centre: CGPoint(x: 207.9, y: 83.8), angleDegrees: 42.8, length: 33.3, thickness: 13.0),
            .start: .capsule(centre: CGPoint(x: 281.7, y: 83.8), angleDegrees: -43.2, length: 33.3, thickness: 12.7),
            // 飞智标志：沿描边的外轮廓（含两翼）。
            .guide: .polygon(pts("226.7,38.7 245,45 262.3,38.4 263.7,38.4 265.6,40.3 264.7,43.7 252.3,61.3 246.6,74.6 238.5,73.5 234.6,62.4 224.3,45.7 224.1,41.1")),
        ],
        .xboxSeries: [
            // 中央键：白色圆形键帽（暗缝定圆）。
            .guide: .ellipse(CGRect(x: 511.1 - 37.7, y: 117.6 - 37.7, width: 37.7 * 2, height: 37.7 * 2)),
            // View / Menu 是圆形键帽，Share 是胶囊，都坐在一圈暗缝里。
            .back: .polygon(pts("459.3,214 457.2,220.7 452.9,225.9 447.3,229.2 438.9,230.1 432.2,229.2 426.2,225.4 421.9,219.1 421,214 422.2,206.2 426.5,199.5 433.2,195.1 441,193.5 448.8,195.1 455.1,199.9")),
            .start: .polygon(pts("600.7,214 598.3,220.8 593.6,225.6 586,228.9 577.8,229.8 573.3,229 567.4,225.2 563.1,219.1 561.9,214 563.3,206.3 567.5,199.5 574.2,195.1 582,193.5 589.8,195.1 596.1,199.9")),
            .share: .polygon(pts("534.9,266 532.1,271.9 526.3,275.4 518.6,277.2 510,276.5 503.2,277.8 492.1,276.3 487.7,272 486.3,266 488,260.1 494.6,254.2 499.9,252.9 520.3,252.6 526.3,253.5 531.9,256.9")),
        ],
        .dualshock4: [
            .back: .capsule(centre: CGPoint(x: 284.7, y: 84.1), angleDegrees: 89.2, length: 50.1, thickness: 25.1),
            .start: .capsule(centre: CGPoint(x: 683.0, y: 84.4), angleDegrees: 88.9, length: 50.1, thickness: 27.3),
            // PS 键是圆键帽，沿用标定框的圆。
            .guide: .ellipse(CGRect(x: 458.59, y: 291.73, width: 50.14, height: 52.13)),
        ],
        .dualsense: [
            .back: .capsule(centre: CGPoint(x: 325.7, y: 111.0), angleDegrees: 78.7, length: 48.6, thickness: 25.1),
            .start: .capsule(centre: CGPoint(x: 866.5, y: 111.5), angleDegrees: -78.0, length: 51.3, thickness: 26.0),
            // PS 键是 Logo 下方的长条键，不是 Logo 本身。
            .guide: .polygon(pts("617.7,452.4 621.6,454.4 623,459 621.2,462.2 616.9,463.9 575,464 571.3,462.7 569.1,459.9 570,455 573.1,453.1")),
            .touchpad: .polygon(pts("657.7,26.3 769,32 826.9,40.1 826.9,46.9 824.5,48.8 827,57 825.9,77.9 812.1,135.1 795.9,220.9 790.5,239.5 773.2,261.2 755.6,271.6 737,275 450,275 433.1,271.9 412.8,257.2 398.1,232.9 390.9,189.1 366.1,75.9 365,58 368.4,47.4 377.8,38.8 383.1,37.1 436,31 506,27")),
        ],
        .f310: [
            .back: .roundedRect(CGRect(x: 288.8, y: 178.5, width: 42, height: 24), radius: 12),
            .start: .roundedRect(CGRect(x: 430.1, y: 178.5, width: 42, height: 24), radius: 12),
            .mode: .roundedRect(CGRect(x: 304.9, y: 244.2, width: 32, height: 14), radius: 7),
            // 罗技键：圆角面。
            .guide: .roundedRect(CGRect(x: 341, y: 191, width: 76.5, height: 53), radius: 20),
        ],
    ]

    // MARK: 扳机

    static func trigger(_ region: GamepadArtworkRegion, for skin: GamepadSkin) -> Trigger? {
        triggers[skin == .generic ? .f310 : skin]?[region]
    }

    private static let triggers: [GamepadSkin: [GamepadArtworkRegion: Trigger]] = [
        // 正面只看得见扳机露出肩键的那一道弧面：下沿是与肩键之间的暗缝（沿缝描线）。
        .xboxSeries: [
            // 靠握把的一端是斜线，往外趋平。
            .triggerL: .band(seam: pts("213.5,80.5 243.5,67.5 270.5,59.5 301.5,54.5 333.5,52.5")),
            .triggerR: .band(seam: pts("690.5,52.5 714.5,53.5 750.5,59.5 781.5,68.5 810.5,81.5")),
        ],
        // DualSense 的 L2 / R2 是顶角那块黑色件，与白色肩键对比清楚，直接描边。
        .dualsense: [
            .triggerL: .face(pts("273.7,17.4 308.7,22.3 310.9,25.1 312.5,43.5 304.6,43.6 302.9,27.1 296.1,26.1 297.9,44.9 227.1,56.1 158.5,70.5 161.8,50.8 187.3,35.3 213.3,25.3 234.1,20.1")),
            .triggerR: .face(pts("932.7,17.4 970.9,23.1 990.7,29.3 1014.7,40.3 1030.6,51.4 1033.5,70.5 1021.6,67.7 1020.4,49.4 1012.8,47.5 1009.5,47.8 1011.1,62.9 1013.4,65.3 1012,66 953.9,54.1 879.1,42.9 881.1,25.1 885.3,21.3 906,18")),
        ],
        // F310 的扳机在背面，正面看不到；沿用原来落在顶部肩键件上的位置，但收进那块实体里。
        .f310: [
            .triggerL: .face(pts("170,77 214,81 236,90 240,95 236,99 150,99 143,96 146,90 160,82")),
            .triggerR: .face(pts("585,77 541,81 519,90 515,95 519,99 605,99 612,96 609,90 595,82")),
        ],
    ]
}
