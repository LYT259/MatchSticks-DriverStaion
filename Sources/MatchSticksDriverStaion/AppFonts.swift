import AppKit
import CoreText
import SwiftUI
import DSCore

/// FIRST Driver Station 界面用的字体登记。
///
/// 官方 FIRST Driver Station 内嵌 Roboto（界面文字）与 Roboto Mono（数值、下拉框内容、坐标轴）。
/// 这里随包带上同一款（`Resources/Fonts/`，来源与许可见该目录的 README-FONTS.txt），
/// 启动时登记进本进程。只对显式用 `AppFonts.roboto` / `AppFonts.robotoMono` 的视图生效，
/// 应用其余部分仍是系统字体。
enum AppFonts {
    private static let bundled: [(name: String, ext: String)] = [
        ("Roboto-Regular", "ttf"),
        ("Roboto-Medium", "ttf"),
        ("Roboto-Bold", "ttf"),
        ("RobotoMono-Variable", "ttf"),
    ]

    private static let registration: Void = {
        for font in bundled {
            guard let url = resourceURL(font.name, font.ext) else {
                Diag.write("随包字体缺失：\(font.name).\(font.ext)")
                continue
            }
            var error: Unmanaged<CFError>?
            if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) { continue }
            // 系统里已经装了同名字体时返回「已登记」，不算失败。
            let failure = error?.takeUnretainedValue() as NSError?
            let alreadyRegistered = (failure?.code ?? 0) == CTFontManagerError.alreadyRegistered.rawValue
            Diag.write("随包字体登记：\(font.name) \(alreadyRegistered ? "系统已有同名字体，沿用" : "失败 \(failure?.localizedDescription ?? "未知原因")")")
        }
    }()

    /// 把随包字体登记进本进程。幂等、线程安全；文件缺失或登记失败只写日志，不影响其余界面。
    static func registerBundled() {
        _ = registration
    }

    /// 静态 Roboto 字体按字重映射到已登记的 PostScript 名，避免对非可变字体施加 `.weight(...)`
    /// 在 macOS 26 上打印 `Unable to update Font Descriptor's weight` 告警并丢失 Medium / Bold 字重。
    static func robotoPostScriptName(for weight: Font.Weight) -> String {
        switch weight {
        case .bold, .heavy, .black, .semibold:
            return "Roboto-Bold"
        case .medium:
            return "Roboto-Medium"
        default:
            return "Roboto-Regular"
        }
    }

    /// Roboto Mono 的命名实例 PostScript 名（同样避开 SwiftUI `.weight(...)` 对自定义字体描述符的告警）。
    static func robotoMonoPostScriptName(for weight: Font.Weight) -> String {
        switch weight {
        case .bold, .heavy, .black:
            return "RobotoMono-Bold"
        case .semibold:
            return "RobotoMono-SemiBold"
        case .medium:
            return "RobotoMono-Medium"
        default:
            return "RobotoMono-Regular"
        }
    }

    static func roboto(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        registerBundled()
        return .custom(robotoPostScriptName(for: weight), size: size)
    }

    static func robotoMono(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        registerBundled()
        return .custom(robotoMonoPostScriptName(for: weight), size: size)
    }

    /// 供测试与诊断：随包字体的资源地址（Fonts 子目录，兼容被摊平到资源包根目录的情况）。
    static func resourceURL(_ name: String, _ ext: String) -> URL? {
        Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fonts")
            ?? Bundle.module.url(forResource: name, withExtension: ext)
    }

    /// 随包字体是否可用（按 PostScript 名取到 NSFont 即算）。
    static func isAvailable(postScriptName: String) -> Bool {
        NSFont(name: postScriptName, size: 12) != nil
    }
}
