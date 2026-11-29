import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(WinSDK)
import WinSDK
#endif

/// DSCore 资源包（`MatchSticksDriverStaion_DSCore.bundle`，内含 en.lproj 英文表）的定位。
///
/// 为什么不用 `Bundle.module`：SwiftPM 生成的访问器在找不到包时直接 `fatalError`，而 DSCore 作为
/// 动态库被 Rust / C 宿主 dlopen 时（Tauri 壳、FFI 冒烟）定位规则常常失败——2026-11-29 实体 Linux 上
/// 首次加载 `libDSCoreFFI.so` 就在模块初始化时崩在这里。本定位器永不崩溃：找不到即返回 nil，
/// 英文表退化为空（中文键仍可显示），并只在首次失败时向 stderr 记一行。
///
/// 查找顺序：
/// 1. 环境变量 `DSCORE_RESOURCE_BUNDLE`（包目录的绝对路径；宿主打包时设置）；
/// 2. 本动态库所在目录（dladdr / GetModuleHandleEx）——SwiftPM 产物目录、Tauri 资源目录都是这种布局；
/// 3. 可执行文件旁（SwiftPM 测试 / 命令行产物的布局）及其 `Contents/Resources`（打包版 .app 布局）。
enum DSCoreResources {
    static let bundleName = "MatchSticksDriverStaion_DSCore.bundle"

    private static let bundle: Bundle? = {
        let candidates = candidateURLs()
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let bundle = Bundle(url: url) { return bundle }
        }
        FileHandle.standardError.write(Data("DSCore: resource bundle not found (English table disabled); tried:\n".utf8))
        for url in candidates { FileHandle.standardError.write(Data("  \(url.path)\n".utf8)) }
        return nil
    }()

    static var current: Bundle? { bundle }

    /// 动态库所在目录（基于本类型中一个静态变量的地址反查所属镜像）。
    static var libraryDirectory: String? {
        #if canImport(WinSDK)
        var hModule: HMODULE? = nil
        let addr = unsafeBitCast(bundleNameStorage, to: UnsafeRawPointer.self)
        // GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS (0x4) | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT (0x2)
        guard GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG(rawValue: 6), LPCWSTR(bitPattern: Int(bitPattern: addr)), &hModule),
              hModule != nil else { return nil }
        var buffer = [WCHAR](repeating: 0, count: 32768)
        let length = GetModuleFileNameW(hModule, &buffer, DWORD(buffer.count))
        guard length > 0 else { return nil }
        let path = String(decoding: buffer[..<Int(length)], as: UTF16.self)
        return URL(fileURLWithPath: path).deletingLastPathComponent().path
        #elseif canImport(Darwin)
        var info = dl_info()
        let addr = unsafeBitCast(bundleNameStorage, to: UnsafeRawPointer.self)
        guard dladdr(addr, &info) != 0, let fname = info.dli_fname else { return nil }
        return URL(fileURLWithPath: String(cString: fname)).deletingLastPathComponent().path
        #else
        // Linux：Glibc 模块未暴露 dladdr；从 /proc/self/maps 找含 DSCore 代码的镜像（libDSCoreFFI.so 或宿主）。
        guard let maps = try? String(contentsOfFile: "/proc/self/maps", encoding: .utf8) else { return nil }
        for line in maps.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            if fields.count >= 6, fields[5].contains("libDSCore") {
                return URL(fileURLWithPath: String(fields[5])).deletingLastPathComponent().path
            }
        }
        return nil
        #endif
    }

    private static let bundleNameStorage: UnsafePointer<CChar> = UnsafePointer(strdup(bundleName)!)

    private static func candidateURLs() -> [URL] {
        var urls: [URL] = []
        if let override = ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"], !override.isEmpty {
            urls.append(URL(fileURLWithPath: override))
        }
        if let dir = libraryDirectory {
            let base = URL(fileURLWithPath: dir)
            urls.append(base.appendingPathComponent(bundleName))
            urls.append(base.deletingLastPathComponent().appendingPathComponent("Resources/\(bundleName)"))
            urls.append(base.deletingLastPathComponent().appendingPathComponent("resources/\(bundleName)"))
        }
        let main = Bundle.main
        urls.append(main.bundleURL.appendingPathComponent(bundleName))
        urls.append(main.bundleURL.appendingPathComponent("Contents/Resources/\(bundleName)"))
        if let resources = main.resourceURL { urls.append(resources.appendingPathComponent(bundleName)) }
        return urls
    }
}
