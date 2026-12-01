import AppKit

// Removes the background matte left around a controller silhouette when its artwork was cut
// away from a light (or shadowed) background. Reproducible: the same input always gives the same
// output, and the UI tests (ArtworkIntegrityTests) hold the result to "no visible light fringe".
//
// usage: swift clean-artwork-edges.swift <input.png> <output.png> [--dark-shell]
//
// --dark-shell (the black Xbox Series artwork) also removes opaque matte near the outer contour
// with the rules marked "dark shell" below. They rest on facts about that photo (nothing genuine
// near the contour is brighter than 0.62; the light comes from above) and must not be applied to
// a light-coloured shell, where the shell itself is that bright.
//
// What it does, per pixel, in straight (non-premultiplied) RGBA as stored in the file:
//  * A semi-transparent pixel keeps its place on the edge but takes the colour of the opaque
//    body next to it. When it is lighter than that body it was mixed with a light background:
//    its alpha is reduced by that matte fraction, so the edge keeps its anti-aliasing without
//    the pale band. When it is darker than every body pixel around it, it is a cast shadow and
//    becomes fully transparent.
//  * The outermost opaque pixel is compared with the body a few pixels further in. If it is
//    clearly lighter, the matte also reached inside the silhouette and the pixel takes the body
//    colour. A much larger difference means a genuinely different part (a white shell beside a
//    black grip) and is left alone.
//  * Dark shell only. Opaque matte near the outer contour (within 7 px of the outside). The photo
//    is lit from above, so the rim along the top, the bumpers' top faces and the bevelled shoulder
//    edges are genuine and stay. Everywhere, a pixel brighter than 0.62 is a white speck. Below the
//    shoulder edges (y > 125) the black shell has no bright rim at all, so there a pixel at least
//    0.30 brighter than the darkest opaque pixel within fourteen pixels is background that stayed
//    opaque (the ground reflection under the grips, the thin line under the body between the
//    grips, matte in the notch between the grips). Such a pixel keeps only the share of body
//    colour left in it, and below 3/4 it is dropped.
//  * Pixels away from any opaque body are dropped. Dark shell only: so is a speck that was bright
//    as photographed and now has mostly clear neighbours, and so is any island of opaque pixels,
//    because the shell is one piece.
//  * Dark shell only: the pass is repeated until nothing changes, since removing matte exposes a
//    new rim that the rim rule then has to see once more. The default mode runs once, as before.
// Colours inside the silhouette are not touched.

struct Pixels {
    let width: Int
    let height: Int
    var red: [Double]
    var green: [Double]
    var blue: [Double]
    var alpha: [Double]

    init?(url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.bitsPerPixel == 32, image.bitsPerComponent == 8,
              let data = image.dataProvider?.data else {
            FileHandle.standardError.write("unsupported image: \(url.path)\n".data(using: .utf8)!)
            return nil
        }
        width = image.width
        height = image.height
        let count = width * height
        let bytes = [UInt8](data as Data)
        let row = image.bytesPerRow
        let first = image.alphaInfo == .premultipliedFirst || image.alphaInfo == .first || image.alphaInfo == .noneSkipFirst
        let premultiplied = image.alphaInfo == .premultipliedFirst || image.alphaInfo == .premultipliedLast
        let hasAlpha = image.alphaInfo != .none && image.alphaInfo != .noneSkipFirst && image.alphaInfo != .noneSkipLast
        var reds = [Double](repeating: 0, count: count), greens = reds, blues = reds, alphas = reds
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * row + x * 4, index = y * width + x
                let a = hasAlpha ? Double(bytes[first ? offset : offset + 3]) / 255 : 1
                alphas[index] = a
                let divide = premultiplied && a > 0 ? a : 1
                reds[index] = min(1, Double(bytes[first ? offset + 1 : offset]) / 255 / divide)
                greens[index] = min(1, Double(bytes[offset + (first ? 2 : 1)]) / 255 / divide)
                blues[index] = min(1, Double(bytes[offset + (first ? 3 : 2)]) / 255 / divide)
            }
        }
        red = reds
        green = greens
        blue = blues
        alpha = alphas
    }

    func luminance(_ index: Int) -> Double { 0.299 * red[index] + 0.587 * green[index] + 0.114 * blue[index] }

    /// Chamfer distance in pixels to the nearest clear pixel; outside the image counts as clear.
    func distanceToClear() -> [Double] {
        let count = width * height
        var distance = [Double](repeating: Double(width + height), count: count)
        for index in 0..<count where alpha[index] <= 0.02 { distance[index] = 0 }
        let side = 1.0, diagonal = 1.41421356237
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                guard distance[index] > 0 else { continue }
                var best = Double(width + height)
                if x > 0 { best = min(best, distance[index - 1] + side) }
                if y > 0 {
                    best = min(best, distance[index - width] + side)
                    if x > 0 { best = min(best, distance[index - width - 1] + diagonal) }
                    if x < width - 1 { best = min(best, distance[index - width + 1] + diagonal) }
                }
                distance[index] = best
            }
        }
        if height > 0 {
            for y in stride(from: height - 1, through: 0, by: -1) {
                for x in stride(from: width - 1, through: 0, by: -1) {
                    let index = y * width + x
                    guard distance[index] > 0 else { continue }
                    var best = distance[index]
                    if x < width - 1 { best = min(best, distance[index + 1] + side) }
                    if y < height - 1 {
                        best = min(best, distance[index + width] + side)
                        if x < width - 1 { best = min(best, distance[index + width + 1] + diagonal) }
                        if x > 0 { best = min(best, distance[index + width - 1] + diagonal) }
                    }
                    distance[index] = best
                }
            }
        }
        return distance
    }

    func write(to url: URL) -> Bool {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            bytes[index * 4] = UInt8((red[index] * 255).rounded())
            bytes[index * 4 + 1] = UInt8((green[index] * 255).rounded())
            bytes[index * 4 + 2] = UInt8((blue[index] * 255).rounded())
            bytes[index * 4 + 3] = UInt8((alpha[index] * 255).rounded())
        }
        // Straight alpha, like every other artwork in the bundle.
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
}

let arguments = CommandLine.arguments
let darkShell = arguments.contains("--dark-shell")
guard arguments.count == (darkShell ? 4 : 3), !arguments.contains(where: { $0.hasPrefix("--") && $0 != "--dark-shell" }),
      var pixels = Pixels(url: URL(fileURLWithPath: arguments[1])) else {
    print("usage: swift clean-artwork-edges.swift <input.png> <output.png> [--dark-shell]")
    exit(1)
}
let width = pixels.width, height = pixels.height
// Dark shell: each pass reads the image as the previous pass left it and is repeated until nothing
// changes, because removing matte exposes a new rim that the rim rule then has to see once more.
var distance: [Double] = []
var originalRed: [Double] = [], originalGreen: [Double] = [], originalBlue: [Double] = [], originalAlpha: [Double] = []
func originalLuminance(_ index: Int) -> Double { 0.299 * originalRed[index] + 0.587 * originalGreen[index] + 0.114 * originalBlue[index] }
// Brightness as photographed, before any rule recoloured the pixel; a speck stays a speck.
let photographedLuminance: [Double] = (0..<(width * height)).map { 0.299 * pixels.red[$0] + 0.587 * pixels.green[$0] + 0.114 * pixels.blue[$0] }

var cleanedPartial = 0, droppedShadow = 0, cleanedRim = 0, removedSpecks = 0, passes = 0
while true {
    passes += 1
    distance = pixels.distanceToClear()
    originalRed = pixels.red
    originalGreen = pixels.green
    originalBlue = pixels.blue
    originalAlpha = pixels.alpha
    let alphaBefore = pixels.alpha

    // A bright (as photographed) opaque pixel below the shoulders with mostly clear neighbours is a last
    // bit of matte, not shell. Judged on the photographed brightness, because the rim rule may already
    // have recoloured it dark in the same pass that cleared its neighbours.
    for y in (darkShell ? 126 : height)..<height {
        for x in 0..<width {
            let index = y * width + x
            guard pixels.alpha[index] >= 0.98, photographedLuminance[index] >= 0.30, distance[index] <= 7 else { continue }
            var clear = 0
            for dy in -1...1 {
                for dx in -1...1 where !(dx == 0 && dy == 0) {
                    let sampleX = x + dx, sampleY = y + dy
                    if sampleX < 0 || sampleY < 0 || sampleX >= width || sampleY >= height || pixels.alpha[sampleY * width + sampleX] < 0.5 { clear += 1 }
                }
            }
            if clear >= 5 {
                pixels.alpha[index] = 0
                pixels.red[index] = 0
                pixels.green[index] = 0
                pixels.blue[index] = 0
                removedSpecks += 1
            }
        }
    }


    for y in 0..<height {
        for x in 0..<width {
            let index = y * width + x
            let a = originalAlpha[index]
            guard a <= 0.02 || pixels.alpha[index] > 0 else { continue }
            if a >= 0.98 {
                guard distance[index] <= (darkShell ? 7 : 1.5) else { continue }
                // First opaque pixel that is properly inside the silhouette, along the inward normal.
                var gx = 0.0, gy = 0.0
                if x > 0, x < width - 1 { gx = distance[index + 1] - distance[index - 1] }
                if y > 0, y < height - 1 { gy = distance[index + width] - distance[index - width] }
                if abs(gx) < 1e-9, abs(gy) < 1e-9 { gy = 1 }
                let length = (gx * gx + gy * gy).squareRoot()
                gx /= length
                gy /= length
                var px = Double(x), py = Double(y), reference = -1
                for _ in 0..<16 {
                    px += gx / 2
                    py += gy / 2
                    let sampleX = Int(px.rounded()), sampleY = Int(py.rounded())
                    guard sampleX >= 0, sampleY >= 0, sampleX < width, sampleY < height else { break }
                    let sample = sampleY * width + sampleX
                    if originalAlpha[sample] >= 0.98, distance[sample] >= 2.5 {
                        reference = sample
                        break
                    }
                }
                let own = originalLuminance(index)
                if darkShell {
                    // The darkest opaque pixel properly inside the silhouette within fourteen pixels: the
                    // body this pixel sits on. A window rather than a walk, because matte can be an island
                    // with no body behind it along the normal; four pixels in, so that half-tone matte at
                    // the rim cannot pass for the body.
                    var body = -1
                    var bodyValue = 2.0
                    for dy in -14...14 {
                        for dx in -14...14 where dx * dx + dy * dy <= 196 {
                            let sampleX = x + dx, sampleY = y + dy
                            guard sampleX >= 0, sampleY >= 0, sampleX < width, sampleY < height else { continue }
                            let sample = sampleY * width + sampleX
                            guard originalAlpha[sample] >= 0.98, distance[sample] >= 4 else { continue }
                            let value = originalLuminance(sample)
                            if value < bodyValue { bodyValue = value; body = sample }
                        }
                    }
                    // The light in the photo comes from above: below the shoulder edges (y > 125) the shell
                    // has no bright rim at all, so there a pixel clearly brighter than the body is matte.
                    // Higher up the rim along the top and the bevelled shoulder edges are genuine and only
                    // the white specks go.
                    let belowShoulders = Double(y) > 125
                    if body >= 0, own >= 0.62 || (belowShoulders && own - bodyValue >= 0.30) {
                        // Opaque matte: the share of body colour left in it is its coverage.
                        let coverage = (1 - own) / max(0.05, 1 - bodyValue)
                        if coverage >= 0.75 {
                            pixels.alpha[index] = coverage
                            pixels.red[index] = originalRed[body]
                            pixels.green[index] = originalGreen[body]
                            pixels.blue[index] = originalBlue[body]
                            cleanedPartial += 1
                        } else {
                            pixels.alpha[index] = 0
                            pixels.red[index] = 0
                            pixels.green[index] = 0
                            pixels.blue[index] = 0
                            droppedShadow += 1
                        }
                        continue
                    }
                    guard distance[index] <= 1.5 else { continue }
                }
                guard reference >= 0 else { continue }
                let lighter = own - originalLuminance(reference)
                if lighter > 0.10, lighter <= 0.45 {
                    pixels.red[index] = originalRed[reference]
                    pixels.green[index] = originalGreen[reference]
                    pixels.blue[index] = originalBlue[reference]
                    cleanedRim += 1
                }
                continue
            }
            guard a > 0.02 else {
                pixels.alpha[index] = 0
                pixels.red[index] = 0
                pixels.green[index] = 0
                pixels.blue[index] = 0
                continue
            }
            // The body this edge pixel belongs to. An edge pixel that touches an opaque pixel of about
            // its own brightness is part of that piece: a white shell beside a black grip stays shell.
            // Otherwise it belongs to the first opaque pixel met walking inwards, which is how a pale
            // pixel lying outside a thin black part is told apart from the white plate behind it.
            let own = originalLuminance(index)
            var body = -1
            var closest = 0.25
            for dy in -1...1 {
                for dx in -1...1 where !(dx == 0 && dy == 0) {
                    let sampleX = x + dx, sampleY = y + dy
                    guard sampleX >= 0, sampleY >= 0, sampleX < width, sampleY < height else { continue }
                    let sample = sampleY * width + sampleX
                    guard originalAlpha[sample] >= 0.98 else { continue }
                    let difference = abs(originalLuminance(sample) - own)
                    if difference <= closest {
                        closest = difference
                        body = sample
                    }
                }
            }
            if body < 0 {
                var gx = 0.0, gy = 0.0
                if x > 0, x < width - 1 { gx = distance[index + 1] - distance[index - 1] }
                if y > 0, y < height - 1 { gy = distance[index + width] - distance[index - width] }
                if abs(gx) < 1e-9, abs(gy) < 1e-9 { gy = 1 }
                let length = (gx * gx + gy * gy).squareRoot()
                var px = Double(x) + gx / length / 2, py = Double(y) + gy / length / 2
                for _ in 0..<16 {
                    let sampleX = Int(px.rounded()), sampleY = Int(py.rounded())
                    guard sampleX >= 0, sampleY >= 0, sampleX < width, sampleY < height else { break }
                    let sample = sampleY * width + sampleX
                    if originalAlpha[sample] >= 0.98 {
                        body = sample
                        break
                    }
                    px += gx / length / 2
                    py += gy / length / 2
                }
            }
            guard body >= 0 else {
                pixels.alpha[index] = 0
                pixels.red[index] = 0
                pixels.green[index] = 0
                pixels.blue[index] = 0
                droppedShadow += 1
                continue
            }
            let bodyLuminance = originalLuminance(body)
            if own < bodyLuminance - 0.08 {
                // Darker than anything around it: a shadow that was painted outside the controller.
                pixels.alpha[index] = 0
                pixels.red[index] = 0
                pixels.green[index] = 0
                pixels.blue[index] = 0
                droppedShadow += 1
                continue
            }
            let matte = min(1, max(0, (own - bodyLuminance) / max(0.05, 1 - bodyLuminance)))
            // A light background only shows against a dark body; on a light body the same mixture is
            // indistinguishable from the body itself and the alpha is kept as it was.
            let visible = min(1, max(0, (0.6 - bodyLuminance) / 0.5))
            var newAlpha = a * (1 - matte * visible)
            if newAlpha < 0.02 {
                newAlpha = 0
                droppedShadow += 1
            } else {
                cleanedPartial += 1
            }
            pixels.alpha[index] = newAlpha
            pixels.red[index] = newAlpha > 0 ? originalRed[body] : 0
            pixels.green[index] = newAlpha > 0 ? originalGreen[body] : 0
            pixels.blue[index] = newAlpha > 0 ? originalBlue[body] : 0
        }
    }
    if !darkShell || pixels.alpha == alphaBefore || passes >= 6 { break }
}

// Dark shell: with the matte gone, a few dark pixels of the shadow under a grip tip can be left as an
// island of their own. The shell is one piece, so any island of opaque pixels is leftover and goes.
var orphanIslands = 0
if darkShell {
    var visited = [Bool](repeating: false, count: width * height)
    for start in 0..<(width * height) where pixels.alpha[start] >= 0.98 && !visited[start] {
        var island = [start]
        var frontier = [start]
        visited[start] = true
        while let current = frontier.popLast() {
            let x = current % width, y = current / width
            for dy in -1...1 {
                for dx in -1...1 where !(dx == 0 && dy == 0) {
                    let sampleX = x + dx, sampleY = y + dy
                    guard sampleX >= 0, sampleY >= 0, sampleX < width, sampleY < height else { continue }
                    let sample = sampleY * width + sampleX
                    guard !visited[sample], pixels.alpha[sample] >= 0.98 else { continue }
                    visited[sample] = true
                    island.append(sample)
                    frontier.append(sample)
                }
            }
        }
        guard island.count < 32 else { continue }
        orphanIslands += 1
        for index in island {
            pixels.alpha[index] = 0
            pixels.red[index] = 0
            pixels.green[index] = 0
            pixels.blue[index] = 0
        }
    }
}

let output = URL(fileURLWithPath: arguments[2])
guard pixels.write(to: output) else {
    print("could not write \(output.path)")
    exit(1)
}
print("cleaned \(arguments[1]): \(width)x\(height), edge pixels recoloured \(cleanedPartial), matte/shadow removed \(droppedShadow), rim recoloured \(cleanedRim), specks removed \(removedSpecks), islands removed \(orphanIslands)")
