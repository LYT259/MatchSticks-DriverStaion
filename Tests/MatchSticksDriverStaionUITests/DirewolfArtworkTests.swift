import AppKit
import CryptoKit
import DSCore

func direwolfArtworkTests(_ check: (@autoclosure () -> Bool, String) -> Void) {
    let spec = GamepadArtworkCatalog.spec(for: .direwolf4)
    check(spec.imageName == "direwolf4-reference",
          "冰原狼 4 正式界面直接使用飞智官方商品图，不加载模拟重建图")
    check(spec.referenceSize == CGSize(width: 492, height: 341),
          "冰原狼 4 使用官方图片的原生 492×341 尺寸")

    let original: [GamepadArtworkRegion: CGRect] = [
        .leftStick: CGRect(x: 83.87, y: 55.40, width: 86.77, height: 85.50),
        .leftStickCap: CGRect(x: 103.56, y: 69.02, width: 49.37, height: 49.40),
        .rightStick: CGRect(x: 265.56, y: 135.41, width: 76.17, height: 79.66),
        .rightStickCap: CGRect(x: 273.22, y: 144.75, width: 59.71, height: 52.00),
        .dpad: CGRect(x: 148.87, y: 130.52, width: 71.83, height: 75.39),
        .faceNorth: CGRect(x: 345.69, y: 52.79, width: 31.51, height: 31.86),
        .faceEast: CGRect(x: 375.48, y: 84.24, width: 32.42, height: 31.17),
        .faceSouth: CGRect(x: 344.01, y: 113.65, width: 33.14, height: 31.20),
        .faceWest: CGRect(x: 314.08, y: 82.70, width: 30.99, height: 31.63),
        .back: CGRect(x: 190.72, y: 73.16, width: 32.58, height: 24.90),
        .start: CGRect(x: 265.21, y: 73.60, width: 31.71, height: 24.15),
        .guide: CGRect(x: 230.46, y: 33.47, width: 29.08, height: 35.97),
    ]
    for (region, expected) in original {
        check(spec.regions[region] == expected,
              "冰原狼 \(region.rawValue) 使用官方原图坐标，实际 \(String(describing: spec.regions[region]))")
    }

    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let imageURL = root.appendingPathComponent("Sources/MatchSticksDriverStaion/Resources/Gamepads/direwolf4-reference.png")
    guard let data = try? Data(contentsOf: imageURL),
          let image = NSImage(contentsOf: imageURL)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        check(false, "冰原狼官方原生资源可读取")
        return
    }
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    check(hash == "1bcbad60aaf2e37c2e8d9c9733346b4421bce0ab2268437e9b3af740493dfd69",
          "冰原狼图片与已核查的飞智 Space Station 官方资源逐字节一致")
    check(image.width == 492 && image.height == 341, "冰原狼官方图片保持原生像素尺寸")
    guard let pixels = image.dataProvider?.data else {
        check(false, "冰原狼官方图片透明度可读取")
        return
    }
    let bytes = [UInt8](pixels as Data)
    for (x, y) in [(0, 0), (image.width - 1, 0), (0, image.height - 1), (image.width - 1, image.height - 1)] {
        check(bytes[y * image.bytesPerRow + x * 4 + 3] == 0,
              "冰原狼官方图片四角透明，无白块 (\(x), \(y))")
    }
}
