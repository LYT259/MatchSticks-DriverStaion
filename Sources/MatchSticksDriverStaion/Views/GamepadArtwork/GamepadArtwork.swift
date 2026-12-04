import SwiftUI
import DSCore

enum GamepadArtworkRegion: String {
    case leftStick, leftStickCap, rightStick, rightStickCap
    case dpad, faceNorth, faceEast, faceSouth, faceWest
    case shoulderL, shoulderR, triggerL, triggerR
    case back, start, guide, share, touchpad, backL, backR, mode, modeLED
}

struct FlightStickPose: Equatable {
    let pitch: Double
    let roll: Double
    let twist: Double
    static let zero = FlightStickPose(pitch: 0, roll: 0, twist: 0)
}

struct GamepadArtworkSpec {
    let imageName: String
    let referenceSize: CGSize
    let regions: [GamepadArtworkRegion: CGRect]
    var movingImageName: String? = nil
    var flightPivot: CGPoint? = nil

    func flightPose(left: GamepadStickState, twist: GamepadStickState, in size: CGSize) -> FlightStickPose {
        func clamp(_ value: Float) -> CGFloat {
            value.isFinite ? min(1, max(-1, CGFloat(value))) : 0
        }
        let x = clamp(left.x), y = clamp(left.yUp)
        let gain = CGFloat(FlightGripSurface.maxTilt) / max(1, hypot(x, y))
        return FlightStickPose(pitch: Double(y * gain), roll: Double(x * gain),
                              twist: Double(clamp(twist.x)) * Double(FlightGripSurface.maxTwist))
    }

    func region(_ region: GamepadArtworkRegion, in size: CGSize) -> CGRect {
        guard let source = regions[region], referenceSize.width > 0, referenceSize.height > 0 else {
            return .zero
        }
        let scale = min(size.width / referenceSize.width, size.height / referenceSize.height)
        let origin = CGPoint(
            x: (size.width - referenceSize.width * scale) / 2,
            y: (size.height - referenceSize.height * scale) / 2)
        return CGRect(
            x: origin.x + source.minX * scale,
            y: origin.y + source.minY * scale,
            width: source.width * scale,
            height: source.height * scale)
    }

}

enum GamepadArtworkCatalog {
    static func spec(for skin: GamepadSkin) -> GamepadArtworkSpec {
        switch skin {
        case .dualshock4: return dualshock4
        case .dualsense: return dualsense
        case .xboxSeries: return xboxSeries
        case .f310, .generic: return f310
        case .extreme3DPro: return extreme3DPro
        case .direwolf4: return direwolf4
        }
    }

    private static let dualshock4 = GamepadArtworkSpec(
        imageName: "dualshock4", referenceSize: CGSize(width: 967, height: 604),
        regions: [
            .leftStick: CGRect(x: 243.20, y: 232.59, width: 173.60, height: 184.20),
            .leftStickCap: CGRect(x: 271.84, y: 260.17, width: 117.71, height: 109.04),
            .rightStick: CGRect(x: 547.43, y: 234.25, width: 177.25, height: 182.73),
            .rightStickCap: CGRect(x: 584.22, y: 259.91, width: 117.80, height: 109.53),
            .dpad: CGRect(x: 89.46, y: 86.55, width: 193.75, height: 183.05),
            .faceNorth: CGRect(x: 751.6, y: 75.1, width: 70, height: 70),
            .faceEast: CGRect(x: 823.0, y: 146.6, width: 70, height: 70),
            .faceSouth: CGRect(x: 752.1, y: 218.3, width: 70, height: 70),
            .faceWest: CGRect(x: 680.4, y: 146.0, width: 70, height: 70),
            .back: CGRect(x: 270.0, y: 58.8, width: 30.3, height: 48.4),
            .start: CGRect(x: 668.0, y: 58.8, width: 29.2, height: 46.2),
            .guide: CGRect(x: 458.59, y: 291.73, width: 50.14, height: 52.13),
            .touchpad: CGRect(x: 326, y: 31, width: 318, height: 182),
        ])

    private static let dualsense = GamepadArtworkSpec(
        imageName: "dualsense", referenceSize: CGSize(width: 1192, height: 848),
        regions: [
            .leftStick: CGRect(x: 317.6, y: 311.4, width: 177.6, height: 177.6),
            .leftStickCap: CGRect(x: 351.2, y: 345, width: 110.4, height: 110.4),
            .rightStick: CGRect(x: 696.8, y: 306.6, width: 177.6, height: 177.6),
            .rightStickCap: CGRect(x: 730.4, y: 345, width: 110.4, height: 110.4),
            .dpad: CGRect(x: 125.6, y: 129, width: 225.6, height: 225.6),
            .faceNorth: CGRect(x: 918, y: 114, width: 76, height: 76),
            .faceEast: CGRect(x: 1003, y: 199, width: 76, height: 76),
            .faceSouth: CGRect(x: 918, y: 284, width: 76, height: 76),
            .faceWest: CGRect(x: 833, y: 199, width: 76, height: 76),
            .shoulderL: CGRect(x: 158, y: 16.2, width: 156, height: 55.2),
            .shoulderR: CGRect(x: 878, y: 16.2, width: 156, height: 55.2),
            .triggerL: CGRect(x: 158, y: 16.2, width: 156, height: 55.2),
            .triggerR: CGRect(x: 878, y: 16.2, width: 156, height: 55.2),
            .back: CGRect(x: 284, y: 57, width: 72, height: 91.2),
            .start: CGRect(x: 821.6, y: 52.2, width: 72, height: 100.8),
            .guide: CGRect(x: 533.6, y: 340.2, width: 110.4, height: 110.4),
            .touchpad: CGRect(x: 360.8, y: 28.2, width: 456, height: 254.4),
        ])

    private static let xboxSeries = GamepadArtworkSpec(
        imageName: "xbox-series", referenceSize: CGSize(width: 1023, height: 736),
        regions: [
            .leftStick: CGRect(x: 190, y: 135, width: 140, height: 145),
            .leftStickCap: CGRect(x: 215, y: 160, width: 90, height: 90),
            .rightStick: CGRect(x: 565, y: 290, width: 145, height: 150),
            .rightStickCap: CGRect(x: 590, y: 315, width: 95, height: 95),
            .dpad: CGRect(x: 310, y: 295, width: 145, height: 150),
            .faceNorth: CGRect(x: 723.7, y: 117.0, width: 71, height: 71),
            .faceEast: CGRect(x: 788.8, y: 183.8, width: 71, height: 71),
            .faceSouth: CGRect(x: 724.3, y: 246.3, width: 71, height: 71),
            .faceWest: CGRect(x: 658.8, y: 180.3, width: 71, height: 71),
            .shoulderL: CGRect(x: 190, y: 45, width: 135, height: 60),
            .shoulderR: CGRect(x: 700, y: 45, width: 135, height: 60),
            .triggerL: CGRect(x: 205, y: 30, width: 115, height: 55),
            .triggerR: CGRect(x: 700, y: 30, width: 115, height: 55),
            .back: CGRect(x: 418.8, y: 191.3, width: 45, height: 46.5),
            .start: CGRect(x: 560.0, y: 192.0, width: 44.5, height: 46),
            .guide: CGRect(x: 465, y: 75, width: 90, height: 90),
            .share: CGRect(x: 483.8, y: 252.0, width: 55, height: 32.5),
        ])

    private static let f310 = GamepadArtworkSpec(
        imageName: "f310", referenceSize: CGSize(width: 755, height: 556),
        regions: [
            .leftStick: CGRect(x: 210, y: 290, width: 135, height: 140),
            .leftStickCap: CGRect(x: 230.5, y: 306.5, width: 95.5, height: 98.5),
            .rightStick: CGRect(x: 405, y: 290, width: 135, height: 140),
            .rightStickCap: CGRect(x: 427.5, y: 306.5, width: 95.5, height: 98.5),
            .dpad: CGRect(x: 110, y: 165, width: 145, height: 145),
            .faceNorth: CGRect(x: 551.8, y: 171.3, width: 45, height: 45),
            .faceEast: CGRect(x: 601.8, y: 221.9, width: 45, height: 45),
            .faceSouth: CGRect(x: 551.7, y: 273.5, width: 45, height: 45),
            .faceWest: CGRect(x: 501.5, y: 222.7, width: 45, height: 45),
            .shoulderL: CGRect(x: 120, y: 65, width: 120, height: 55),
            .shoulderR: CGRect(x: 515, y: 65, width: 120, height: 55),
            .triggerL: CGRect(x: 130, y: 55, width: 105, height: 50),
            .triggerR: CGRect(x: 520, y: 55, width: 105, height: 50),
            .back: CGRect(x: 290.6, y: 176.5, width: 38.4, height: 28),
            .start: CGRect(x: 431.9, y: 176.5, width: 38.5, height: 28),
            .guide: CGRect(x: 340, y: 185, width: 80, height: 65),
            .mode: CGRect(x: 304.0, y: 243.0, width: 33.7, height: 16.3),
            .modeLED: CGRect(x: 351.0, y: 257.8, width: 7.8, height: 8.6),
        ])

    private static let extreme3DPro = GamepadArtworkSpec(
        imageName: "extreme3dpro-base", referenceSize: CGSize(width: 1510, height: 1112),
        regions: [
            .dpad: CGRect(x: 724, y: 244, width: 80, height: 80),
            .faceNorth: CGRect(x: 816, y: 262, width: 43, height: 62),
            .faceEast: CGRect(x: 669, y: 264, width: 42, height: 61),
            .faceSouth: CGRect(x: 687, y: 322, width: 67, height: 86),
            .faceWest: CGRect(x: 774, y: 324, width: 67, height: 85),
            .shoulderL: CGRect(x: 552, y: 369, width: 64, height: 102),
            .shoulderR: CGRect(x: 477, y: 329, width: 73, height: 113),
            .triggerL: CGRect(x: 725, y: 39, width: 75, height: 38),
            .triggerR: CGRect(x: 589, y: 885, width: 169, height: 121),
            .back: CGRect(x: 539, y: 484, width: 60, height: 109),
            .start: CGRect(x: 475, y: 458, width: 56, height: 135),
            .guide: CGRect(x: 536, y: 616, width: 63, height: 105),
            .share: CGRect(x: 476, y: 615, width: 53, height: 127),
            .backR: CGRect(x: 930, y: 364, width: 67, height: 72),
        ],
        movingImageName: "extreme3dpro-handle", flightPivot: CGPoint(x: 765.5, y: 601))

    private static let direwolf4 = GamepadArtworkSpec(
        imageName: "direwolf4-reference", referenceSize: CGSize(width: 492, height: 341),
        regions: [
            .leftStick: CGRect(x: 83.87, y: 55.40, width: 86.77, height: 85.50),
            .leftStickCap: CGRect(x: 103.56, y: 69.02, width: 49.37, height: 49.40),
            .rightStick: CGRect(x: 265.56, y: 135.41, width: 76.17, height: 79.66),
            .rightStickCap: CGRect(x: 273.22, y: 144.75, width: 59.71, height: 52),
            .dpad: CGRect(x: 148.87, y: 130.52, width: 71.83, height: 75.39),
            .faceNorth: CGRect(x: 345.69, y: 52.79, width: 31.51, height: 31.86),
            .faceEast: CGRect(x: 375.48, y: 84.24, width: 32.42, height: 31.17),
            .faceSouth: CGRect(x: 344.01, y: 113.65, width: 33.14, height: 31.20),
            .faceWest: CGRect(x: 314.08, y: 82.70, width: 30.99, height: 31.63),
            .back: CGRect(x: 190.72, y: 73.16, width: 32.58, height: 24.90),
            .start: CGRect(x: 265.21, y: 73.60, width: 31.71, height: 24.15),
            .guide: CGRect(x: 230.46, y: 33.47, width: 29.08, height: 35.97),
        ])
}

enum GamepadArtworkImageSource {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = GamepadSkin.allCases.count
        return cache
    }()

    static func image(named name: String) -> NSImage? {
        let key = name as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let url = Bundle.module.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    static func imageMaskingStickCaps(_ image: CGImage, capRegions: [CGRect]) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setBlendMode(.clear)
        for region in capRegions where region.origin.x.isFinite && region.origin.y.isFinite &&
            region.width.isFinite && region.height.isFinite && region.width > 0 && region.height > 0 {
            context.fillEllipse(in: CGRect(x: region.minX, y: CGFloat(height) - region.maxY,
                                           width: region.width, height: region.height))
        }
        return context.makeImage()
    }

    static func crop(_ image: CGImage, rect: CGRect) -> CGImage? {
        guard rect.width > 0, rect.height > 0, rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite else { return nil }
        return image.cropping(to: rect.integral)
    }
}
