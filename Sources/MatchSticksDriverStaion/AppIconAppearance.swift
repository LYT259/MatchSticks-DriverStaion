import AppKit
import DSCore

// MARK: - 应用图标运行时外观（样式 × 外观两维偏好，参考 PathBlender app-icon.ts / dock-icon.ts）
//
// 语义：设置页提供互相独立的「图标样式」（彩色 / 单色）与「图标外观」（跟随系统 / 固定浅色 /
// 固定深色），经 DSModel 的 didSet 即时生效并落独立设置键（appIconStyle / appIconAppearance），
// 与界面主题（appearanceMode → NSApp.appearance）互不影响。运行时把两维解析为四张白名单
// Bundle.module 图稿之一，显式推给 NSApplication.shared.applicationIconImage。
//
// 「跟随系统」的真实系统深浅来源（2026-11-23 本机活体切换实证，全部公开 API）：
// - 触发：DistributedNotificationCenter 的 AppleInterfaceThemeChangedNotification——系统每次
//   浅/深切换逐条投递，通知本身不带方向信息，由读侧解析新值；
// - 读值：全局 AppleInterfaceStyle（NSGlobalDomain）。进程内 CFPreferences 缓存不随外部变化
//   刷新（实测切换后 0.5s 仍返回旧值、CFPreferencesAppSynchronize 不失效缓存），plist 文件
//   落盘更慢；persistentDomain(forName:) 每次回 cfprefsd 取值，实测通知到达瞬间即新值——
//   只能用它。键缺失 = 浅色（macOS 浅色模式不写该键）。
// NSApp.effectiveAppearance 不能当「系统」来源：界面外观固定（NSApp.appearance 覆盖）时它
// 跟随覆盖值、系统切换也不再改变它，会把图标跟随系统误绑到界面主题上。
// Finder / 启动台图标由应用包内的 icon catalog 随系统渲染；运行时固定选择只影响 Dock。

/// 图标样式（彩色 / 单色）：两维图标偏好之一；另一维是图标外观（复用 AppearanceMode）。
enum IconStyle: String, CaseIterable, Sendable {
    case color = "color"
    case monochrome = "monochrome"
}

/// 四张白名单图稿（Bundle.module 文件名，不含扩展名）。
/// 资源只能来自这四个文件：加载入口只接受 style/dark 组合或清单内文件名，
/// 不存在接受任意路径的入口（清单外的名字在访问文件系统之前即被拒绝）。
enum AppIconArtwork {
    static let whitelist: Set<String> = [
        "app-icon-day", "app-icon-night", "app-icon-mono-day", "app-icon-mono-night",
    ]

    /// 联机模式左侧栏品牌图标的四张白名单图稿（仅用于侧栏品牌区，不影响 Dock 图标）。
    static let wirelessWhitelist: Set<String> = [
        "wireless-day", "wireless-night", "wireless-mono-day", "wireless-mono-night",
    ]

    /// 已加载图稿缓存的 bundle 键上限：生产只用 .module 一个 bundle，额外槽位留给预览 / 测试 bundle。
    /// 每个 bundle 只缓存白名单内文件，故总条目数也不超过 maxCachedBundles × whitelist.count。
    static let maxCachedBundles = 16

    /// 已加载图稿缓存：键 = bundle 路径 + 文件名（不同 bundle 互不串味）。设置页卡片
    /// body 每次求值都取图稿，命中即返回同一 NSImage，不再重读 1024 PNG；缺失（nil）
    /// 不入缓存。用 NSLock 保护的强引用 LRU 字典而非 NSCache：系统内存压力不会随时
    /// 回收条目（#419），白名单内 4 张静态图体积小、数量有硬上限，常驻内存可控。
    private static let loadedImages = ImageCacheStorage(maxBundles: maxCachedBundles)

    private final class ImageCacheStorage: @unchecked Sendable {
        private let lock = NSLock()
        private let maxBundles: Int
        private var imagesByBundle: [String: [String: NSImage]] = [:]
        private var bundleRecency: [String] = []   // 最久未用在前，最近使用在末尾；调用方须持锁

        init(maxBundles: Int) {
            self.maxBundles = max(1, maxBundles)
        }

        func image(fileName: String, bundlePath: String) -> NSImage? {
            lock.lock()
            defer { lock.unlock() }
            guard let image = imagesByBundle[bundlePath]?[fileName] else { return nil }
            touch(bundlePath)
            return image
        }

        /// 原子「有则返回已有，无则写入并返回给定实例」，保证并发首次加载也共享同一 NSImage。
        func cachedOrStore(_ image: NSImage, fileName: String, bundlePath: String) -> NSImage {
            lock.lock()
            defer { lock.unlock() }
            if let existing = imagesByBundle[bundlePath]?[fileName] {
                touch(bundlePath)
                return existing
            }
            var files = imagesByBundle[bundlePath] ?? [:]
            files[fileName] = image
            imagesByBundle[bundlePath] = files
            touch(bundlePath)
            while imagesByBundle.count > maxBundles, let oldest = bundleRecency.first {
                bundleRecency.removeFirst()
                imagesByBundle.removeValue(forKey: oldest)
            }
            return image
        }

        private func touch(_ bundlePath: String) {
            bundleRecency.removeAll { $0 == bundlePath }
            bundleRecency.append(bundlePath)
        }
    }

    /// 样式 × 深浅 → 图稿文件名。
    static func fileName(style: IconStyle, dark: Bool) -> String {
        switch (style, dark) {
        case (.color, false): return "app-icon-day"
        case (.color, true): return "app-icon-night"
        case (.monochrome, false): return "app-icon-mono-day"
        case (.monochrome, true): return "app-icon-mono-night"
        }
    }

    /// 联机模式样式 × 深浅 → 无线双摇杆图稿文件名。
    static func wirelessFileName(style: IconStyle, dark: Bool) -> String {
        switch (style, dark) {
        case (.color, false): return "wireless-day"
        case (.color, true): return "wireless-night"
        case (.monochrome, false): return "wireless-mono-day"
        case (.monochrome, true): return "wireless-mono-night"
        }
    }

    private static func loadAllowedImage(fileName: String, allowed: Set<String>, bundle: Bundle) -> NSImage? {
        guard allowed.contains(fileName),
              let url = bundle.url(forResource: fileName, withExtension: "png") else { return nil }
        let bundlePath = bundle.bundlePath
        if let cached = loadedImages.image(fileName: fileName, bundlePath: bundlePath) { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        return loadedImages.cachedOrStore(image, fileName: fileName, bundlePath: bundlePath)
    }

    /// 按白名单文件名加载（清单外一律 nil；不接受的路径形态同样被清单拒绝）。
    /// 白名单在缓存与文件系统之前拒绝；命中缓存返回同一实例，未命中才读盘一次。
    static func image(fileName: String, bundle: Bundle = .module) -> NSImage? {
        loadAllowedImage(fileName: fileName, allowed: whitelist, bundle: bundle)
    }

    /// 按样式 × 深浅加载白名单图稿。
    static func image(style: IconStyle, dark: Bool, bundle: Bundle = .module) -> NSImage? {
        image(fileName: fileName(style: style, dark: dark), bundle: bundle)
    }

    /// 按联机模式无线图稿白名单文件名加载（清单外一律 nil）。
    static func wirelessImage(fileName: String, bundle: Bundle = .module) -> NSImage? {
        loadAllowedImage(fileName: fileName, allowed: wirelessWhitelist, bundle: bundle)
    }

    /// 按样式 × 深浅加载联机模式无线双摇杆图稿。
    static func wirelessImage(style: IconStyle, dark: Bool, bundle: Bundle = .module) -> NSImage? {
        wirelessImage(fileName: wirelessFileName(style: style, dark: dark), bundle: bundle)
    }
}

/// 运行时图标中心：解析两维偏好，向 Dock 与侧栏品牌区提供同一份图稿。
/// artworkLoader / systemDarkProvider / applier 可注入（UI 干测试不触碰真实 Dock 与
/// 真实系统外观；图稿缺失时静默 no-op，绝不把图标置空）。
@Observable
@MainActor
final class AppIconCenter {
    /// 系统深浅切换的分布式通知名（Apple 惯用名，非 AppKit API；机制见文件头注释）。
    static let systemAppearanceChangedNotificationName = "AppleInterfaceThemeChangedNotification"

    /// 真实系统是否深色：读全局 AppleInterfaceStyle（免缓存路径见文件头注释；
    /// 键缺失 = 浅色，只认 "Dark"）。与 NSApp.appearance 覆盖无关。
    static func systemPrefersDark() -> Bool {
        let style = UserDefaults.standard
            .persistentDomain(forName: "NSGlobalDomain")?["AppleInterfaceStyle"] as? String
        return style?.caseInsensitiveCompare("Dark") == .orderedSame
    }

    private(set) var pushedFileNames: [String] = []
    private(set) var artwork: NSImage?
    private(set) var wirelessArtwork: NSImage?

    var style: IconStyle = .color
    var mode: AppearanceMode = .system

    @ObservationIgnored var artworkLoader: (String) -> NSImage? = { AppIconArtwork.image(fileName: $0) }
    @ObservationIgnored var wirelessArtworkLoader: (String) -> NSImage? = { AppIconArtwork.wirelessImage(fileName: $0) }
    @ObservationIgnored var systemDarkProvider: () -> Bool = { AppIconCenter.systemPrefersDark() }
    @ObservationIgnored var applier: (NSImage) -> Void = { NSApplication.shared.applicationIconImage = $0 }
    /// 系统深浅切换的通知中心：默认仍是 DistributedNotificationCenter.default()，生产跟随系统逻辑不变；
    /// 测试注入独立的进程内 NotificationCenter，避免并行测试进程间经分布式广播互相投递（#474）。
    @ObservationIgnored var notificationCenter: NotificationCenter = DistributedNotificationCenter.default()

    @ObservationIgnored private var appearanceObserver: NSObjectProtocol?
    @ObservationIgnored private var observedCenter: NotificationCenter?

    /// 偏好变化入口（设置页 didSet / 启动恢复后各调一次）：更新两维并立即重推。
    func update(style: IconStyle, mode: AppearanceMode) {
        self.style = style
        self.mode = mode
        reapply()
    }

    /// 解析当前两维偏好（跟随系统读 systemDarkProvider）并显式推送图稿。
    func reapply() {
        let dark = mode == .system ? systemDarkProvider() : mode == .dark
        let name = AppIconArtwork.fileName(style: style, dark: dark)
        let wirelessName = AppIconArtwork.wirelessFileName(style: style, dark: dark)
        let wirelessImage = wirelessArtworkLoader(wirelessName)
        guard let image = artworkLoader(name) else { return }
        pushedFileNames.append(name)
        artwork = image
        wirelessArtwork = wirelessImage
        applier(image)
    }

    /// 左侧栏品牌图标：进入联机模式时切换为无线双摇杆样式，其余模式保持默认图稿；
    /// 无线图稿缺失时安全回退默认图稿，绝不改变 Dock 图标。
    func sidebarArtwork(isMultiplayerMode: Bool) -> NSImage? {
        isMultiplayerMode ? (wirelessArtwork ?? artwork) : artwork
    }

    /// 监听系统深浅切换（默认订阅分布式通知中心）：仅跟随系统模式重推；固定浅色/深色不受影响。
    /// 重复调用不重复注册。
    func startObservingSystemAppearance() {
        guard appearanceObserver == nil else { return }
        observedCenter = notificationCenter
        appearanceObserver = notificationCenter.addObserver(
            forName: Notification.Name(Self.systemAppearanceChangedNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.systemAppearanceChanged()
            }
        }
    }

    /// 停止观察并清理全部 observer。
    func stopObservingSystemAppearance() {
        if let appearanceObserver, let observedCenter {
            observedCenter.removeObserver(appearanceObserver)
        }
        appearanceObserver = nil
        observedCenter = nil
    }

    private func systemAppearanceChanged() {
        guard mode == .system else { return }
        reapply()
    }

    deinit {
        if let appearanceObserver, let observedCenter {
            observedCenter.removeObserver(appearanceObserver)
        }
    }
}
