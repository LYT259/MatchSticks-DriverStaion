import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// 文件系统适配器必须在同一个受保护目录上完成检查与操作。调用者不能传任意文件名。
public protocol AICLIFileSystem: Sendable {
    func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool
    func available(_ executable: URL) -> Bool
    func occupied(_ url: URL) -> Bool
}

public struct AICLIPath: Sendable {
    public enum Action: String, Sendable { case health, install, uninstall }
    #if os(Windows)
    static let name = "msds-ai-cli.exe"
    static let product = "MatchSticksDriverStaionCLI.exe"
    static let separator: Character = ";"
    #else
    static let name = "msds-ai-cli"
    static let product = "MatchSticksDriverStaionCLI"
    static let separator: Character = ":"
    #endif
    private let home: URL
    private let executable: URL
    private let searchPath: String
    private let fs: any AICLIFileSystem

    public init(home: URL, executable: URL, searchPath: String, fileSystem: any AICLIFileSystem = AILocalCLIFileSystem()) {
        self.home = home
        self.executable = executable
        self.searchPath = searchPath
        fs = fileSystem
    }

    public static func bundled() throws -> Self {
        guard let parent = Bundle.main.executableURL?.deletingLastPathComponent() else { throw unsafePath }
        return Self(home: FileManager.default.homeDirectoryForCurrentUser,
                    executable: parent.appendingPathComponent(product),
                    searchPath: ProcessInfo.processInfo.environment["PATH"] ?? "")
    }

    static let unsafePath = AIDenial(code: .deniedByPolicy, reason: "unsafe_cli_path")

    public func perform(_ action: Action) throws -> AIJSON {
        guard home.isFileURL, executable.isFileURL, executable.lastPathComponent == Self.product,
              !home.path.utf8.contains(0), !executable.path.utf8.contains(0),
              home.pathComponents.count > 1 else { throw Self.unsafePath }
        let available = fs.available(executable)
        if action == .install && !available { throw AIDenial(code: .unavailable, reason: "cli_binary_missing_or_untrusted") }
        let installed = try fs.update(home: home, executable: executable, action: action)
        let bin = home.appendingPathComponent(".local/bin", isDirectory: true)
        var onPath = false
        var shadowed = false
        for item in searchPath.split(separator: Self.separator, omittingEmptySubsequences: false) {
            guard (String(item) as NSString).isAbsolutePath else { shadowed = true; continue }
            let dir = URL(fileURLWithPath: String(item), isDirectory: true)
            if dir.path == bin.path { onPath = true; break }
            if fs.occupied(dir.appendingPathComponent(Self.name)) { shadowed = true }
        }
        return ["installed": .bool(installed), "binaryAvailable": .bool(available), "onPath": .bool(onPath),
                "shadowed": .bool(shadowed), "healthy": .bool(installed && available && onPath && !shadowed)]
    }
}

public struct AILocalCLIFileSystem: AICLIFileSystem {
    public init() {}
    private static let serial = NSLock()
    public func occupied(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) || AISafePath.isSymbolicLink(url)
    }
    public func available(_ executable: URL) -> Bool {
        guard !AISafePath.isSymbolicLink(executable), AISafePath.isRegularFile(executable) else { return false }
        #if os(Windows)
        return ordinary(executable, directory: false)
        #else
        var info = stat()
        return lstat(executable.path, &info) == 0 && (info.st_uid == geteuid() || info.st_uid == 0)
            && info.st_mode & 0o022 == 0 && access(executable.path, X_OK) == 0
            && executable.resolvingSymlinksInPath().path == executable.path
        #endif
    }

    public func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool {
        Self.serial.lock()
        defer { Self.serial.unlock() }
        let refused = AICLIPath.unsafePath
        #if os(Windows)
        let fm = FileManager.default
        var parent = home
        guard ordinary(parent, directory: true) else { throw refused }
        for name in [".local","bin"] {
            parent.appendPathComponent(name, isDirectory: true)
            if !occupied(parent) {
                guard action == .install else { return false }
                try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            }
            guard ordinary(parent, directory: true) else { throw refused }
        }
        let item = parent.appendingPathComponent(AICLIPath.name)
        if occupied(item) {
            guard let target = try? fm.destinationOfSymbolicLink(atPath: item.path),
                  target.utf8.elementsEqual(executable.path.utf8) else { throw refused }
            if action == .uninstall {
                let deleted: Bool = item.path.withCString(encodedAs: UTF16.self) { DeleteFileW($0) }
                guard deleted else { throw refused }
                return false
            }
            return true
        }
        if action != .install { return false }
        // 不提权。系统未允许当前用户创建符号链接时直接失败。
        try fm.createSymbolicLink(atPath: item.path, withDestinationPath: executable.path)
        return true
        #else
        guard home.resolvingSymlinksInPath().path == home.path else { throw refused }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(home.path, flags)
        guard root >= 0 else { throw refused }
        var handle = FileHandle(fileDescriptor: root, closeOnDealloc: true)
        defer { try? handle.close() }
        for child in [".local", "bin", ""] {
            let directory = handle.fileDescriptor
            var info = stat()
            guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw refused }
            if child.isEmpty { break }
            var next = openat(directory, child, flags)
            if next < 0 && errno == ENOENT {
                guard action == .install else { return false }
                guard mkdirat(directory, child, 0o700) == 0 else { throw refused }
                next = openat(directory, child, flags)
            }
            guard next >= 0 else { throw refused }
            handle = FileHandle(fileDescriptor: next, closeOnDealloc: true)
        }
        let directory = handle.fileDescriptor
        let name = AICLIPath.name
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlinkat(directory, name, &buffer, 4096)
        if count >= 0 {
            guard count < buffer.count, buffer.prefix(count).map({ UInt8(bitPattern: $0) }).elementsEqual(executable.path.utf8)
            else { throw refused }
            if action == .uninstall {
                guard unlinkat(directory, name, 0) == 0 else { throw refused }
                return false
            }
            return true
        }
        guard errno == ENOENT else { throw refused }
        guard action == .install else { return false }
        guard symlinkat(executable.path, directory, name) == 0 else { throw refused }
        return true
        #endif
    }

    #if os(Windows)
    private func ordinary(_ url: URL, directory: Bool) -> Bool {
        let attributes = url.path.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        return attributes != DWORD.max && attributes & 0x400 == 0 && (attributes & 0x10 != 0) == directory
    }
    #endif
}
