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

    /// 顶点超过 8 个的轮廓是一次描出来的，带 1 像素的台阶；切角一遍把台阶抹圆。
    var points: [CGPoint] {
        switch self {
        case .ellipse(let rect):
            return (0..<48).map { step in
                let angle = Double(step) * 2 * Double.pi / 48
                return CGPoint(x: rect.midX + rect.width / 2 * CGFloat(cos(angle)),
                               y: rect.midY + rect.height / 2 * CGFloat(sin(angle)))
            }
        case .polygon(let points) where points.count > 8:
            return Self.chaikin(points)
        case .polygon(let points):
            return points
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
            .up: pts("190,127 190,128 194,128 198,130 202,134 201,137 205,141 207,141 207,143 212,143 221,153 152,153 171,135 171,133 175,129"),
            .down: pts("220,184 220,185 217,185 217,187 200,203 194,206 191,206 191,207 179,207 179,206 176,206 170,203 162,194 160,194 152,186"),
            .left: pts("170,153 170,184 151,184 146,173 143,172 144,160 147,155"),
            // 右臂：靠 hub 的一侧有一条斜向的亮棱，键面以 hub 的右上角为界补齐。
            .right: pts("202,153 222,153 228,162 228,172 226,172 226,175 224,175 224,177 220,180 220,184 202,184"),
        ],
        // 四颗独立按键：圆角方形，朝中心的一侧收成尖。
        .dualshock4: [
            .up: pts("201.0,131.0 201.1,146.4 199.7,149.7 185.3,164.0 181.0,165.6 176.5,165.2 163.7,153.6 159.6,147.4 160.1,139.7 157.3,134.1 159.0,125.1 155.5,116.2 157.2,112.7 167.2,107.1 181.0,106.0 194.5,107.6 200.4,111.6"),
            .down: pts("205.6,232.0 206.3,246.6 204.5,250.0 194.4,255.3 177.8,256.3 167.6,255.2 157.3,250.2 154.0,247.6 152.7,243.7 154.7,224.9 160.4,211.4 172.2,199.2 181.0,194.8 185.7,196.3 189.6,199.8"),
            .left: pts("166.6,181.0 161.9,189.5 143.8,204.9 127.2,202.3 119.6,206.1 115.6,206.0 106.7,194.4 102.5,177.4 108.2,159.2 116.3,157.3 119.3,155.1 123.2,155.6 130.0,160.0 149.4,161.6 162.1,172.4"),
            .right: pts("255.0,181.0 252.8,196.2 247.4,205.9 243.8,207.1 215.2,204.2 199.1,190.1 193.9,181.0 195.3,176.0 198.8,171.8 215.0,157.6 222.4,155.5 244.1,154.2 247.7,155.6"),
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
    private static let dualsenseUpperButton = pts("""
        263.6,172.0 262.5,179.6 256.8,194.8 243.8,208.6 239.3,212.2 234.0,213.5 228.8,211.4 208.9,191.3 205.9,172.0
        206.4,156.1 211.2,149.2 218.9,145.9 234.0,144.5 253.5,146.6 260.8,151.5
        """)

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
            .guide: .polygon(pts("""
                227,38 227,39 233,40 233,41 238,42 238,43 243,44 243,45 247,45 247,44 249,44 249,43 252,43 252,42 254,42 254,41
                260,40 260,39 262,39 262,38 264,38 264,39 266,40 266,42 265,42 265,44 263,45 263,47 261,48 261,50 259,51 259,53
                256,55 256,57 255,57 255,58 254,58 254,60 252,61 251,66 250,66 250,69 249,69 249,71 248,71 248,74 247,74 247,75
                238,74 238,71 237,71 237,69 236,69 235,62 233,61 232,57 230,56 230,54 228,53 227,49 226,49 226,48 225,48 225,46
                224,46 224,40
                """)),
        ],
        .xboxSeries: [
            // 中央键：白色圆形键帽（暗缝定圆）。
            .guide: .ellipse(CGRect(x: 511.1 - 37.7, y: 117.6 - 37.7, width: 37.7 * 2, height: 37.7 * 2)),
            // View / Menu 是圆形键帽，Share 是胶囊，都坐在一圈暗缝里。
            .back: .polygon(pts("""
                459.4,214.0 457.2,220.7 452.9,225.9 447.3,229.2 438.9,230.1 432.2,229.3 428.0,227.0 423.0,221.5 421.0,214.0
                422.2,206.2 426.5,199.5 433.2,195.1 441.0,193.5 448.8,195.1 455.1,199.9
                """)),
            .start: .polygon(pts("""
                600.6,214.0 599.4,218.7 595.5,224.3 587.9,228.3 577.8,229.8 573.3,229.0 567.3,225.3 563.2,219.0 561.8,214.0
                563.3,206.3 567.5,199.5 574.2,195.1 582.0,193.5 589.8,195.1 594.4,197.8
                """)),
            .share: .polygon(pts("""
                535.2,266.0 532.3,272.0 526.2,275.4 518.6,277.2 510.0,275.9 506.9,277.6 503.2,277.7 491.8,276.5 487.4,272.0
                486.1,266.0 487.9,260.1 494.5,254.1 500.0,252.9 520.1,252.8 526.5,253.4 532.1,256.9
                """)),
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
            .guide: .polygon(pts("""
                621.6,458.0 619.2,461.1 613.4,462.7 596.0,463.0 578.3,462.8 571.8,461.2 569.2,458.0 570.8,454.7 575.7,452.6
                581.8,452.1 615.8,452.7
                """)),
            .touchpad: .polygon(pts("""
                658,26 758,31 827,39 827,48 824,48 827,55 826,79 817,122 815,123 815,131 812,134 812,145 796,222 791,240 789,240
                787,246 773,262 756,272 739,275 447,275 440,272 432,272 432,270 429,270 428,267 417,262 412,257 411,253 406,249
                400,234 398,234 399,229 391,196 391,188 389,187 387,169 381,150 366,77 365,56 368,48 356,57 356,41 421,32
                """)),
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
            .triggerL: .face(pts("274,17 309,22 311,24 313,44 304,44 303,26 295,26 297,27 299,45 226,56 158,71 161,51 179,39 201,29 220,23 246,18")),
            .triggerR: .face(pts("933,17 972,23 991,29 1015,40 1031,51 1034,71 1021,68 1021,49 1013,47 1009,47 1011,53 1011,64 1014,65 1010,66 955,54 898,45 879,44 881,24 883,22 904,18")),
        ],
        // F310 的扳机在背面，正面看不到；沿用原来落在顶部肩键件上的位置，但收进那块实体里。
        .f310: [
            .triggerL: .face(pts("170,77 214,81 236,90 240,95 236,99 150,99 143,96 146,90 160,82")),
            .triggerR: .face(pts("585,77 541,81 519,90 515,95 519,99 605,99 612,96 609,90 595,82")),
        ],
    ]
}
