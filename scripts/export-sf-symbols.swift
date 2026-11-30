import AppKit

// 导出界面用到的 SF Symbols：按 SwiftUI 里的字号 / 字重渲染成透明底 PNG（2x、3x），并写出尺寸清单。
// 前端用 CSS mask 按 currentColor 着色，等同 SwiftUI 的 template 渲染。
// 用法：swift scripts/export-sf-symbols.swift <outDir>
// 清单 symbols.json：{ "<name>@<size>-<weight>": { "w": 点宽, "h": 点高 } }

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "app/web/src/assets/symbols"
let fm = FileManager.default
try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

struct Spec { let name: String; let size: CGFloat; let weight: NSFont.Weight }
func regular(_ names: [String], _ size: CGFloat) -> [Spec] { names.map { Spec(name: $0, size: size, weight: .regular) } }
func medium(_ names: [String], _ size: CGFloat) -> [Spec] { names.map { Spec(name: $0, size: size, weight: .medium) } }
func semibold(_ names: [String], _ size: CGFloat) -> [Spec] { names.map { Spec(name: $0, size: size, weight: .semibold) } }
func light(_ names: [String], _ size: CGFloat) -> [Spec] { names.map { Spec(name: $0, size: size, weight: .light) } }

// 侧栏 / 状态栏 / 安全栏 / 驾驶页 / 连接页 …（随页面移植逐步补全）
let specs: [Spec] = regular(["steeringwheel", "network", "gamecontroller", "desktopcomputer", "stethoscope", "video", "terminal", "questionmark.circle", "gearshape"], 14)
    + regular(["checkmark.circle.fill", "minus.circle"], 14)
    + semibold(["exclamationmark.octagon.fill", "exclamationmark.triangle.fill", "circle.inset.filled", "antenna.radiowaves.left.and.right.slash"], 14)
    + semibold(["play.fill", "stop.fill", "exclamationmark.octagon.fill"], 17)

func weightName(_ w: NSFont.Weight) -> String {
    switch w {
    case .light: return "light"
    case .regular: return "regular"
    case .medium: return "medium"
    case .semibold: return "semibold"
    default: return "bold"
    }
}

var manifest: [String: Any] = [:]
var missing: [String] = []
for spec in specs {
    let key = "\(spec.name)@\(Int(spec.size))-\(weightName(spec.weight))"
    guard let base = NSImage(systemSymbolName: spec.name, accessibilityDescription: nil) else { missing.append(spec.name); continue }
    let config = NSImage.SymbolConfiguration(pointSize: spec.size, weight: spec.weight)
    guard let image = base.withSymbolConfiguration(config) else { missing.append(spec.name + " (config)"); continue }
    let size = image.size
    manifest[key] = ["w": size.width, "h": size.height]
    for scale in [2, 3] {
        let pw = Int((size.width * CGFloat(scale)).rounded(.up)), ph = Int((size.height * CGFloat(scale)).rounded(.up))
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
        // 坐标系按「点」走：符号是矢量表示，在对应倍率下重新栅格化，而不是放大位图。
        let graphics = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        image.draw(in: NSRect(x: 0, y: 0, width: size.width, height: size.height), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        if let cg = ctx.makeImage() {
            let rep = NSBitmapImageRep(cgImage: cg)
            if let png = rep.representation(using: .png, properties: [:]) {
                let path = "\(outDir)/\(key)@\(scale)x.png"
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}
let json = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
try? json.write(to: URL(fileURLWithPath: "\(outDir)/symbols.json"))
print("exported \(manifest.count) symbols → \(outDir)")
if !missing.isEmpty { print("missing: \(missing)") }
