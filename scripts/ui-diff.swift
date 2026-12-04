// 像素对照：比较 SwiftUI 基准目录与 Tauri 截图目录中同名 PNG，输出每张图的差异比例，并生成红色标记的 diff 图。
// 用法：scripts/ui-diff <referenceDir> <tauriDir> <diffOutDir> [threshold=24]
// 退出码：0 = 全部低于阈值（--max 指定），1 = 有超阈值或缺失/尺寸不符。
import AppKit
import Foundation

struct Args {
    var reference: String
    var tauri: String
    var out: String
    var threshold: Int = 24
    var max: Double = 0.005
}
let arguments = CommandLine.arguments
guard arguments.count >= 4 else {
    FileHandle.standardError.write(Data("usage: ui-diff <referenceDir> <tauriDir> <diffOutDir> [threshold=24] [--max 0.005]\n".utf8))
    exit(64)
}
var args = Args(reference: arguments[1], tauri: arguments[2], out: arguments[3])
if arguments.count > 4, let t = Int(arguments[4]) { args.threshold = t }
if let i = arguments.firstIndex(of: "--max"), i + 1 < arguments.count, let m = Double(arguments[i + 1]) { args.max = m }

func load(_ path: String) -> (CGImage, Int, Int)? {
    guard let image = NSImage(contentsOfFile: path), let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    return (cg, cg.width, cg.height)
}

func pixels(_ cg: CGImage) -> [UInt8] {
    let w = cg.width, h = cg.height
    var data = [UInt8](repeating: 0, count: w * h * 4)
    let space = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return data
}

let fm = FileManager.default
try? fm.createDirectory(atPath: args.out, withIntermediateDirectories: true)
let names = (try? fm.contentsOfDirectory(atPath: args.reference))?.filter { $0.hasSuffix(".png") }.sorted() ?? []
var failures: [String] = []
var worst: [(String, Double)] = []
for name in names {
    let refPath = "\(args.reference)/\(name)", tPath = "\(args.tauri)/\(name)"
    guard let (refCG, rw, rh) = load(refPath) else { failures.append("\(name): reference unreadable"); continue }
    guard let (tCG, tw, th) = load(tPath) else { failures.append("\(name): missing in Tauri captures"); continue }
    if rw != tw || rh != th {
        failures.append("\(name): size differs reference \(rw)x\(rh) vs tauri \(tw)x\(th)")
        continue
    }
    let a = pixels(refCG), b = pixels(tCG)
    var diffCount = 0
    var diffImage = [UInt8](repeating: 0, count: rw * rh * 4)
    var i = 0
    while i < a.count {
        let d = max(abs(Int(a[i]) - Int(b[i])), abs(Int(a[i + 1]) - Int(b[i + 1])), abs(Int(a[i + 2]) - Int(b[i + 2])))
        if d > args.threshold {
            diffCount += 1
            diffImage[i] = 255; diffImage[i + 3] = 255
        } else {
            // faint grey base so the layout is recognisable
            let v = min(255, Int(b[i]) / 3)
            diffImage[i] = UInt8(v); diffImage[i + 1] = UInt8(v); diffImage[i + 2] = UInt8(v); diffImage[i + 3] = 255
        }
        i += 4
    }
    let ratio = Double(diffCount) / Double(rw * rh)
    worst.append((name, ratio))
    let space = CGColorSpaceCreateDeviceRGB()
    if let ctx = CGContext(data: &diffImage, width: rw, height: rh, bitsPerComponent: 8, bytesPerRow: rw * 4, space: space,
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
       let out = ctx.makeImage(), let png = NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(args.out)/\(name)"))
    }
    if ratio > args.max { failures.append("\(name): \(String(format: "%.2f%%", ratio * 100)) differs") }
}
for (name, ratio) in worst.sorted(by: { $0.1 > $1.1 }) {
    print(String(format: "%7.3f%%  %@", ratio * 100, name))
}
print("ui-diff: \(worst.count) compared, \(failures.count) over threshold (\(String(format: "%.2f%%", args.max * 100))) or failing")
for f in failures { print("FAIL \(f)") }
exit(failures.isEmpty ? 0 : 1)
