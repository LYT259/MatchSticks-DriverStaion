import AppKit
import WebKit

// Pixel-parity snapshot of the web UI without the Tauri shell: loads the Vite dev page in reference mode,
// drives `window.__msdsReference.render(page, state)`, and writes the 1100×720 content area as a 2x PNG.
// Same WebKit engine as the Tauri window, so several of these can run in parallel (one Vite port each).
//
// usage: web-snapshot <url> <out.png> [page] [state] [light|dark] [waitMs]
//   url already contains `?reference=1&system=...`; page/state default to operation/disconnected.
let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: web-snapshot <url> <out.png> [page] [state] [light|dark] [waitMs]"); exit(2) }
let url = URL(string: args[1])!
let out = URL(fileURLWithPath: args[2])
let page = args.count > 3 ? args[3] : "operation"
let state = args.count > 4 ? args[4] : "disconnected"
let dark = args.count > 5 && args[5] == "dark"
let waitMs = args.count > 6 ? Int(args[6]) ?? 450 : 450

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// Force a 2x backing scale regardless of the attached displays (clamshell / external 1x monitors):
// WebKit sizes and snapshots the page from the window's backingScaleFactor.
final class RetinaWindow: NSWindow {
    override var backingScaleFactor: CGFloat { 2 }
}
let size = NSSize(width: 1100, height: 720)
func isBuiltIn(_ screen: NSScreen) -> Bool {
    screen.localizedName.contains("Built-in")
}
let screens = NSScreen.screens
guard let target = screens.first(where: isBuiltIn) ?? screens.first else {
    print("snapshot failed: no target screen")
    exit(1)
}
let visible = target.visibleFrame
let origin = NSPoint(x: (visible.midX - size.width / 2).rounded(.down),
                     y: (visible.midY - size.height / 2).rounded(.down))
let window = RetinaWindow(contentRect: NSRect(origin: origin, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
window.isReleasedWhenClosed = false
let configuration = WKWebViewConfiguration()
let webview = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
window.contentView = webview
window.orderBack(nil)
guard let actual = window.screen, actual === target, target.visibleFrame.contains(window.frame) else {
    print("snapshot failed: window is outside \(target.localizedName)")
    exit(1)
}
let placement = isBuiltIn(target) ? "内建屏" : "主显示器（合盖外接，未探测到内建屏）"
print("测试窗口已放到\(placement)：\(target.localizedName) \(window.frame)")

final class Delegate: NSObject, WKNavigationDelegate {
    var onLoad: (() -> Void)?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onLoad?() }
}
let delegate = Delegate()
webview.navigationDelegate = delegate

func finish() {
    webview.takeSnapshot(with: nil) { snapshot, _ in
        guard let snapshot, let tiff = snapshot.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { print("snapshot failed"); exit(1) }
        guard rep.pixelsWide == 2200, rep.pixelsHigh == 1440 else {
            print("snapshot is \(rep.pixelsWide)x\(rep.pixelsHigh), expected 2200x1440")
            exit(1)
        }
        do { try png.write(to: out) } catch { print("cannot write \(out.path): \(error)"); exit(1) }
        print("wrote \(out.path) \(rep.pixelsWide)x\(rep.pixelsHigh)")
        exit(0)
    }
}

delegate.onLoad = {
    // Wait for React to mount the reference hook, then drive the page/state and let layout settle.
    var attempts = 0
    func poll() {
        webview.evaluateJavaScript("typeof window.__msdsReference === 'object'") { value, _ in
            if value as? Bool == true {
                webview.evaluateJavaScript("window.__msdsReference.render('\(page)', '\(state)'); true") { _, _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(waitMs)) { finish() }
                }
            } else if attempts < 100 {
                attempts += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { poll() }
            } else { print("reference hook never appeared"); exit(1) }
        }
    }
    poll()
}
webview.load(URLRequest(url: url))
DispatchQueue.main.asyncAfter(deadline: .now() + 30) { print("timeout"); exit(1) }
app.run()
