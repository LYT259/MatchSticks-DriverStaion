import Foundation
import CoreGraphics
import ImageIO

// 像素对照用的量尺：对截图的某个区域列出「有内容的行 / 列」范围，或取指定点的颜色。
// 坐标一律用逻辑点（内容区 1100×720），内部按 scale 换算到像素。
// 用法：
//   ui-probe rows <image> <x> <y> <w> <h> [--scale 2] [--tol 10] [--gap 0]
//   ui-probe cols <image> <x> <y> <w> <h> [...]
//   ui-probe px   <image> <x> <y> [<x> <y> ...] [--scale 2]
//   ui-probe bg   <image> <x> <y> <w> <h> [--scale 2]

struct Bitmap {
    let w: Int, h: Int, data: [UInt8]
    func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let i = (y * w + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }
}

func load(_ path: String) -> Bitmap? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let w = img.width, h = img.height
    var data = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return Bitmap(w: w, h: h, data: data)
}

func hex(_ c: (Int, Int, Int)) -> String { String(format: "#%02x%02x%02x", c.0, c.1, c.2) }

func distance(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Int {
    max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2))
}

var args = Array(CommandLine.arguments.dropFirst())
var scale = 2.0, tol = 10, gap = 0
var positional: [String] = []
var i = 0
while i < args.count {
    switch args[i] {
    case "--scale": scale = Double(args[i + 1]) ?? 2; i += 2
    case "--tol": tol = Int(args[i + 1]) ?? 10; i += 2
    case "--gap": gap = Int(args[i + 1]) ?? 0; i += 2
    default: positional.append(args[i]); i += 1
    }
}
guard positional.count >= 6 || (positional.count >= 3 && positional[0] == "px") || positional.count >= 8 else {
    print("usage: ui-probe rows|cols|px|bg <image> <x> <y> <w> <h> [--scale 2] [--tol 10] [--gap 0]")
    exit(2)
}
let command = positional[0]
guard let bitmap = load(positional[1]) else { print("cannot load \(positional[1])"); exit(1) }
let rect: [Double] = command == "px" ? [0, 0, 1, 1] : positional[(command == "stamp" || command == "stat" ? 3 : 2)..<(command == "stamp" || command == "stat" ? 7 : 6)].compactMap { Double($0) }

let px0 = Int((rect[0] * scale).rounded()), py0 = Int((rect[1] * scale).rounded())
let px1 = min(bitmap.w, Int(((rect[0] + rect[2]) * scale).rounded())), py1 = min(bitmap.h, Int(((rect[1] + rect[3]) * scale).rounded()))
guard px1 > px0, py1 > py0 else { print("empty region"); exit(1) }

if command == "px" {
    var points: [(Double, Double)] = []
    var rest = positional[2...].makeIterator()
    while let a = rest.next(), let b = rest.next() { points.append((Double(a) ?? 0, Double(b) ?? 0)) }
    for (x, y) in points {
        let bx = min(bitmap.w - 1, max(0, Int((x * scale).rounded()))), by = min(bitmap.h - 1, max(0, Int((y * scale).rounded())))
        print(String(format: "(%6.1f, %6.1f)  %@  a=%d", x, y, hex(bitmap.rgb(bx, by)), bitmap.data[(by * bitmap.w + bx) * 4 + 3]))
    }
    exit(0)
}

// 区域背景色：出现最多的精确颜色（抗锯齿边缘不会成为众数）
var histogram: [Int: Int] = [:]
for y in py0..<py1 {
    for x in px0..<px1 {
        let c = bitmap.rgb(x, y)
        histogram[(c.0 << 16) | (c.1 << 8) | c.2, default: 0] += 1
    }
}
let bgKey = histogram.max { $0.value < $1.value }!.key
let bg = ((bgKey >> 16) & 255, (bgKey >> 8) & 255, bgKey & 255)
if command == "bg" { print("background \(hex(bg))"); exit(0) }

func isInk(_ x: Int, _ y: Int) -> Bool { distance(bitmap.rgb(x, y), bg) > tol }

// stat <refImage> <otherImage> <x> <y> <w> <h>：两张图同一区域的逐像素差统计（最大通道差 > 8 / 16 / 24 / 48 的像素数与最大值）。
if command == "stat" {
    guard let other = load(positional[2]) else { print("stat: cannot load \(positional[2])"); exit(1) }
    let rx = px0, ry = py0, rw = px1 - px0, rh = py1 - py0
    var over = [Int: Int](), maxD = 0
    // 可选参数 [ox oy]（逻辑点）：同一区域在另一张图里的左上角（两张图内容位置不同时用）。
    let oo = positional.count >= 9 ? (Int((Double(positional[7]) ?? 0) * scale), Int((Double(positional[8]) ?? 0) * scale)) : (rx, ry)
    for y in ry..<min(bitmap.h, ry + rh) {
        for x in rx..<min(bitmap.w, rx + rw) {
            let sx = x - rx + oo.0, sy = y - ry + oo.1
            guard sx >= 0, sy >= 0, sx < other.w, sy < other.h else { continue }
            let d = distance(bitmap.rgb(x, y), other.rgb(sx, sy))
            maxD = max(maxD, d)
            for t in [8, 16, 24, 48, 96] where d > t { over[t, default: 0] += 1 }
        }
    }
    if var env = ProcessInfo.processInfo.environment["UI_PROBE_ROWS"] {
        // 逐行最大差（调试用）：UI_PROBE_ROWS=<maxRows>
        let limit = Int(env) ?? 0; env = ""
        for y in ry..<min(bitmap.h, ry + rh) where limit > 0 {
            var lineMax = 0, lineSum = 0
            for x in rx..<min(bitmap.w, rx + rw) {
                let sx = x - rx + oo.0, sy = y - ry + oo.1
                guard sx >= 0, sy >= 0, sx < other.w, sy < other.h else { continue }
                let d = distance(bitmap.rgb(x, y), other.rgb(sx, sy)); lineMax = max(lineMax, d); lineSum += d
            }
            if lineMax > 24 { print(String(format: "  row %4d (y %6.1f): max %3d sum %5d", y, Double(y) / scale, lineMax, lineSum)) }
        }
    }
    // 最佳整数像素位移（UI_PROBE_SHIFT=1 时输出）：区域内容整体平移多少设备像素后差异最小。
    if ProcessInfo.processInfo.environment["UI_PROBE_SHIFT"] != nil {
        var best = (dx: 0, dy: 0, sum: Int.max, over24: 0)
        for dy in -3...3 { for dx in -3...3 {
            var sum = 0, over24 = 0
            for y in (ry + 3)..<(ry + rh - 3) { for x in (rx + 3)..<(rx + rw - 3) {
                let d = distance(bitmap.rgb(x, y), other.rgb(x - rx + oo.0 + dx, y - ry + oo.1 + dy))
                sum += d
                if d > 24 { over24 += 1 }
            } }
            if sum < best.sum { best = (dx, dy, sum, over24) }
        } }
        print(String(format: "shift: best (dx %+d, dy %+d) device px → sum %d, >24: %d", best.dx, best.dy, best.sum, best.over24))
    }
    let total = rw * rh
    print(String(format: "stat: max %d; >8: %d, >16: %d, >24: %d, >48: %d, >96: %d of %d", maxD, over[8] ?? 0, over[16] ?? 0, over[24] ?? 0, over[48] ?? 0, over[96] ?? 0, total))
    exit(0)
}

// stamp <refImage> <symbol.png@2x> <x> <y> <w> <h> <#rrggbb>：把导出的符号按颜色着色后贴到区域左上角（搜索 ±3 设备像素的最佳偏移），
// 与参考图逐像素比较，报告仍不一致的像素数。用来确认导出的 SF Symbol 与 SwiftUI 的渲染一致。
if command == "stamp" {
    guard let symbol = load(positional[2]), let tintHex = UInt32(positional[7].replacingOccurrences(of: "#", with: ""), radix: 16) else {
        print("stamp: cannot load symbol"); exit(1)
    }
    let tint = (Int((tintHex >> 16) & 255), Int((tintHex >> 8) & 255), Int(tintHex & 255))
    var best = (dx: 0, dy: 0, bad: Int.max, sum: Int.max)
    var worst: [String] = []
    for dy in -3...3 {
        for dx in -3...3 {
            var bad = 0, sum = 0
            for y in py0..<py1 {
                for x in px0..<px1 {
                    let sx = x - px0 + dx, sy = y - py0 + dy
                    let bgc = bitmap.rgb(x, y)
                    var out = bg
                    if sx >= 0, sy >= 0, sx < symbol.w, sy < symbol.h {
                        // 导出的符号是黑字透明底：alpha 通道即覆盖率，按 tint 着色后压在区域背景色上
                        let a = Int(symbol.data[(sy * symbol.w + sx) * 4 + 3])
                        if a > 0 {
                            out = ((bg.0 * (255 - a) + tint.0 * a) / 255, (bg.1 * (255 - a) + tint.1 * a) / 255, (bg.2 * (255 - a) + tint.2 * a) / 255)
                        }
                    }
                    let d = distance(out, bgc)
                    sum += d
                    if d > tol { bad += 1 }
                    if d > 12, worst.count < 400, dx == 2, dy == 2 {
                        worst.append(String(format: "(%d,%d) ref=%@ stamp=%@ a=%d", x, y, hex(bgc), hex(out), sx >= 0 && sy >= 0 && sx < symbol.w && sy < symbol.h ? Int(symbol.data[(sy * symbol.w + sx) * 4 + 3]) : -1))
                    }
                }
            }
            if sum < best.sum { best = (dx, dy, bad, sum) }
        }
    }
    let total = (px1 - px0) * (py1 - py0)
    print(String(format: "stamp: best offset (%+d, %+d)px  differing pixels %d / %d (%.3f%%)  sum %d", best.dx, best.dy, best.bad, total,
                 Double(best.bad) / Double(total) * 100, best.sum))
    if worst.count > 0 { print("worst pixels:"); for line in worst.prefix(14) { print("  " + line) } }
    exit(0)
}

switch command {
case "rows":
    var bands: [(Int, Int, Int, Int)] = []
    var start = -1, lastInk = -1, minX = Int.max, maxX = -1
    for y in py0..<py1 {
        var rowMin = Int.max, rowMax = -1
        for x in px0..<px1 where isInk(x, y) { rowMin = min(rowMin, x); rowMax = max(rowMax, x) }
        if rowMax >= 0 {
            if start < 0 { start = y }
            lastInk = y
            minX = min(minX, rowMin); maxX = max(maxX, rowMax)
        } else if start >= 0 && y - lastInk > gap {
            bands.append((start, lastInk, minX, maxX)); start = -1; minX = Int.max; maxX = -1
        }
    }
    if start >= 0 { bands.append((start, lastInk, minX, maxX)) }
    print("bg \(hex(bg))  \(bands.count) bands")
    for (y0, y1, x0, x1) in bands {
        print(String(format: "y %7.2f … %7.2f (h %5.2f)   x %7.2f … %7.2f (w %6.2f)",
                     Double(y0) / scale, Double(y1 + 1) / scale, Double(y1 + 1 - y0) / scale,
                     Double(x0) / scale, Double(x1 + 1) / scale, Double(x1 + 1 - x0) / scale))
    }
case "cols":
    var bands: [(Int, Int, Int, Int)] = []
    var start = -1, lastInk = -1, minY = Int.max, maxY = -1
    for x in px0..<px1 {
        var colMin = Int.max, colMax = -1
        for y in py0..<py1 where isInk(x, y) { colMin = min(colMin, y); colMax = max(colMax, y) }
        if colMax >= 0 {
            if start < 0 { start = x }
            lastInk = x
            minY = min(minY, colMin); maxY = max(maxY, colMax)
        } else if start >= 0 && x - lastInk > gap {
            bands.append((start, lastInk, minY, maxY)); start = -1; minY = Int.max; maxY = -1
        }
    }
    if start >= 0 { bands.append((start, lastInk, minY, maxY)) }
    print("bg \(hex(bg))  \(bands.count) bands")
    for (x0, x1, y0, y1) in bands {
        print(String(format: "x %7.2f … %7.2f (w %6.2f)   y %7.2f … %7.2f (h %5.2f)",
                     Double(x0) / scale, Double(x1 + 1) / scale, Double(x1 + 1 - x0) / scale,
                     Double(y0) / scale, Double(y1 + 1) / scale, Double(y1 + 1 - y0) / scale))
    }
default:
    print("unknown command \(command)"); exit(2)
}
