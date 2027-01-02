import AppKit

// 导出界面用到的 SF Symbols：按 SwiftUI 里的字号 / 字重渲染成透明底 PNG（2x、3x），并写出尺寸清单。
// 前端用 CSS mask 按 currentColor 着色，等同 SwiftUI 的 template 渲染。
// 用法：swift scripts/export-sf-symbols.swift <outDir>
// 清单 symbols.json：{ "<name>@<size>-<weight>": { "w": 点宽, "h": 点高 } }

let outDirArg = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "app/web/src/assets/symbols"
let outDir = URL(fileURLWithPath: outDirArg).standardizedFileURL.path
let fm = FileManager.default
try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

struct Spec { let name: String; let size: CGFloat; let weight: NSFont.Weight }
func regular(_ names: [String], _ size: CGFloat) -> [Spec] { names.map { Spec(name: $0, size: size, weight: .regular) } }
func medium(_ names: [String], _ size: CGFloat) -> [Spec] { names.map { Spec(name: $0, size: size, weight: .medium) } }
func semibold(_ names: [String], _ size: CGFloat) -> [Spec] { names.map { Spec(name: $0, size: size, weight: .semibold) } }
func light(_ names: [String], _ size: CGFloat) -> [Spec] { names.map { Spec(name: $0, size: size, weight: .light) } }

// 侧栏 / 状态栏 / 安全栏 / 驾驶页 / 连接页 …（随页面移植逐步补全）
let specs: [Spec] = pageSpecs() + regular(["steeringwheel", "network", "gamecontroller", "desktopcomputer", "stethoscope", "video", "terminal", "questionmark.circle", "gearshape"], 14)
    + regular(["checkmark.circle.fill", "minus.circle"], 14)
    + semibold(["exclamationmark.octagon.fill", "exclamationmark.triangle.fill", "circle.inset.filled", "antenna.radiowaves.left.and.right.slash"], 14)
    + semibold(["play.fill", "stop.fill", "exclamationmark.octagon.fill"], 17)

// Pages keep their own lists next to the page: app/web/src/pages/*.symbols.txt, one `name size weight` per line
// (weight: light | regular | medium | semibold | bold), `#` starts a comment.
func pageSpecs() -> [Spec] {
    let dir = URL(fileURLWithPath: outDir).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("pages")
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    var specs: [Spec] = []
    let weights: [String: NSFont.Weight] = ["light": .light, "regular": .regular, "medium": .medium, "semibold": .semibold, "bold": .bold]
    for file in files.sorted(by: { $0.path < $1.path }) where file.lastPathComponent.hasSuffix(".symbols.txt") {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let parts = trimmed.split(separator: " ").map(String.init)
            guard parts.count == 3, let size = Double(parts[1]), let weight = weights[parts[2]] else {
                print("export-sf-symbols: bad line in \(file.lastPathComponent): \(line)"); continue
            }
            specs.append(Spec(name: parts[0], size: CGFloat(size), weight: weight))
        }
    }
    return specs
}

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
