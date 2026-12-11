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

    // MARK: 方向键

    static func dpad(_ direction: GamepadDirection, for skin: GamepadSkin) -> GamepadKeyShape? {
        switch skin {
        case .direwolf4, .dualsense, .dualshock4, .f310, .generic:
            return dpadArts[skin == .generic ? .f310 : skin]?[direction].map(GamepadKeyShape.polygon)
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
        .dualsense: [
            .up: pts("245.7,138.4 255.9,140.1 262.7,143.3 270.7,154.3 272,162 268.9,193.9 265.2,201.2 243.2,223.2 237.9,225.9 233.1,225.9 227.8,223.2 204,199 201.1,188.9 199.1,159.1 203.8,147.8 214.3,140.3"),
            .right: pts("313.7,201.4 318.7,202.3 326.2,206.8 329.7,210.3 333.9,220.1 335,247 331.6,261.6 324.2,270.2 315.9,273.9 282.1,271.9 273.3,268.7 249.3,244.7 247,238 249.3,230.3 275.4,205.4 285.1,203.1"),
            .down: pts("237.7,249.4 247.8,256.2 264.2,272.8 268.7,280.3 272,314 270.9,319.9 267.7,326.7 262.8,331.8 253.9,335.9 236,338 217.1,335.9 208.8,332.2 203.3,326.7 200.3,320.7 199,311 201.1,285.1 205.8,273.8 226.2,253.2 230.4,250.4"),
            .left: pts("159.7,201.6 183.9,203.1 194.7,205.3 201.8,210.2 221.7,231.3 223,240 220.7,245.7 197.7,268.7 188.9,271.9 155.1,273.9 146.8,270.2 139.4,261.6 136,247 137.3,219.3 141.3,210.3 145.8,205.8 152.3,202.3"),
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
            .shoulderL: .polygon(pts("88,36 96,30 111,22 130,16 151,12 160,11 167,15 174,21 179,24 169,24 160,23 151,24 130,28 111,34 96,41 88,45")),
            .shoulderR: .polygon(pts("312,24 317,20 325,13 331,11 341,12 361,17 380,23 395,31 401,36 402,46 395,42 380,35 361,29 341,24 331,23 323,23")),
            // 两颗斜向小键：胶囊，倾斜约 43°。
            .back: .capsule(centre: CGPoint(x: 207.9, y: 83.8), angleDegrees: 42.8, length: 33.3, thickness: 13.0),
            .start: .capsule(centre: CGPoint(x: 281.7, y: 83.8), angleDegrees: -43.2, length: 33.3, thickness: 12.7),
            // 飞智标志：沿描边的外轮廓（含两翼）。
            .guide: .polygon(pts("226.7,38.7 245,45 262.3,38.4 263.7,38.4 265.6,40.3 264.7,43.7 252.3,61.3 246.6,74.6 238.5,73.5 234.6,62.4 224.3,45.7 224.1,41.1")),
        ],
        .xboxSeries: [
            .shoulderL: .polygon(pts("185,99 200,89 215,81 240,71 270,62 300,57 325,54 340,53 355,53 355,60 340,61 325,62 300,65 270,70 240,78 215,87 200,94 185,103")),
            .shoulderR: .polygon(pts("668,53 683,53 698,54 723,57 753,62 783,71 808,81 823,89 838,99 838,103 823,94 808,87 783,78 753,70 723,65 698,62 683,61 668,60")),
            // 中央键：白色圆形键帽（暗缝定圆）。
            .guide: .ellipse(CGRect(x: 511.1 - 37.7, y: 117.6 - 37.7, width: 37.7 * 2, height: 37.7 * 2)),
            // View / Menu 是圆形键帽，Share 是胶囊，都坐在一圈暗缝里。
            .back: .polygon(pts("459.3,214 457.2,220.7 452.9,225.9 447.3,229.2 438.9,230.1 432.2,229.2 426.2,225.4 421.9,219.1 421,214 422.2,206.2 426.5,199.5 433.2,195.1 441,193.5 448.8,195.1 455.1,199.9")),
            .start: .polygon(pts("600.7,214 598.3,220.8 593.6,225.6 586,228.9 577.8,229.8 573.3,229 567.4,225.2 563.1,219.1 561.9,214 563.3,206.3 567.5,199.5 574.2,195.1 582,193.5 589.8,195.1 596.1,199.9")),
            .share: .polygon(pts("534.9,266 532.1,271.9 526.3,275.4 518.6,277.2 510,276.5 503.2,277.8 492.1,276.3 487.7,272 486.3,266 488,260.1 494.6,254.2 499.9,252.9 520.3,252.6 526.3,253.5 531.9,256.9")),
        ],
        .dualshock4: [
            .shoulderL: .polygon(pts("128,25 137,17 153,11 167,6 192,3 207,4 227,7 239,11 244,14 245,23 227,23 213,22 193,23 167,23 153,24 137,26 128,29")),
            .shoulderR: .polygon(pts("723,23 723,14 731,10 744,6 760,4 775,3 800,6 814,11 830,17 838,25 838,29 830,26 814,24 800,23 775,23 754,22 740,23")),
            .back: .capsule(centre: CGPoint(x: 284.7, y: 84.1), angleDegrees: 89.2, length: 50.1, thickness: 25.1),
            .start: .capsule(centre: CGPoint(x: 683.0, y: 84.4), angleDegrees: 88.9, length: 50.1, thickness: 27.3),
            // PS 键是圆键帽，沿用标定框的圆。
            .guide: .ellipse(CGRect(x: 458.59, y: 291.73, width: 50.14, height: 52.13)),
        ],
        .dualsense: [
            .shoulderL: .polygon(pts("273.7,17.4 308.7,22.3 310.9,25.1 312.5,43.5 304.6,43.6 302.9,27.1 296.1,26.1 297.9,44.9 227.1,56.1 158.5,70.5 161.8,50.8 187.3,35.3 213.3,25.3 234.1,20.1")),
            .shoulderR: .polygon(pts("932.7,17.4 970.9,23.1 990.7,29.3 1014.7,40.3 1030.6,51.4 1033.5,70.5 1021.6,67.7 1020.4,49.4 1012.8,47.5 1009.5,47.8 1011.1,62.9 1013.4,65.3 1012,66 953.9,54.1 879.1,42.9 881.1,25.1 885.3,21.3 906,18")),
            .back: .capsule(centre: CGPoint(x: 325.7, y: 111.0), angleDegrees: 78.7, length: 48.6, thickness: 25.1),
            .start: .capsule(centre: CGPoint(x: 866.5, y: 111.5), angleDegrees: -78.0, length: 51.3, thickness: 26.0),
            .guide: .polygon(pts("589.7,355.5 606.7,360.3 612.7,363.3 616.2,366.8 619.9,375.1 620.5,388.5 632.7,393.3 635.7,397.3 635,402 631.2,406.2 598.1,417.9 579.9,412.1 567.3,410.7 561.4,408.6 556.8,404.2 556.1,400.1 559.3,395.3 582.6,385.6 583.1,360.1 584.8,356.8")),
            .microphone: .polygon(pts("617.7,452.4 621.6,454.4 623,459 621.2,462.2 616.9,463.9 575,464 571.3,462.7 569.1,459.9 570,455 573.1,453.1")),
            .touchpad: .polygon(pts("657.7,26.3 769,32 826.9,40.1 826.9,46.9 824.5,48.8 827,57 825.9,77.9 812.1,135.1 795.9,220.9 790.5,239.5 773.2,261.2 755.6,271.6 737,275 450,275 433.1,271.9 412.8,257.2 398.1,232.9 390.9,189.1 366.1,75.9 365,58 368.4,47.4 377.8,38.8 383.1,37.1 436,31 506,27")),
        ],
        .f310: [
            .shoulderL: .polygon(pts("142,97 150,90 165,85 179,83 200,82 209,84 215,92 215,99 195,99 179,100 165,102 150,105 140,107")),
            .shoulderR: .polygon(pts("548,99 549,92 555,87 563,84 579,85 594,87 607,90 615,95 617,107 607,107 594,105 578,103 558,100")),
            .back: .roundedRect(CGRect(x: 288.8, y: 178.5, width: 42, height: 24), radius: 12),
            .start: .roundedRect(CGRect(x: 430.1, y: 178.5, width: 42, height: 24), radius: 12),
            .mode: .roundedRect(CGRect(x: 304.9, y: 244.2, width: 32, height: 14), radius: 7),
            // 罗技键：圆角面。
            .guide: .roundedRect(CGRect(x: 341, y: 191, width: 76.5, height: 53), radius: 20),
        ],
    ]
}
