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

/// 只读健康检查对受管 CLI 路径的判定结果。
public enum AICLIPathStatus: Sendable, Equatable {
    case installed
    case notInstalled
    case issue(String)
}

/// 文件系统适配器必须在同一个受保护目录上完成检查与操作。调用者不能传任意文件名。
public protocol AICLIFileSystem: Sendable {
    func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool
    func available(_ executable: URL) -> Bool
    func occupied(_ url: URL) -> Bool
    func inspect(home: URL, executable: URL) -> AICLIPathStatus
}

public extension AICLIFileSystem {
    func inspect(home: URL, executable: URL) -> AICLIPathStatus {
        do {
            return try update(home: home, executable: executable, action: .health) ? .installed : .notInstalled
        } catch let denial as AIDenial {
            return .issue(denial.reason)
        } catch {
            return .issue(AICLIPath.unsafePath.reason)
        }
    }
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

    public static func healthReport(installed: Bool, available: Bool, onPath: Bool, shadowed: Bool,
                                    pathIssue: String?) -> AIJSON {
        [
            "installed": .bool(installed),
            "binaryAvailable": .bool(available),
            "onPath": .bool(onPath),
            "shadowed": .bool(shadowed),
            "healthy": .bool(installed && available && onPath && !shadowed && pathIssue == nil),
            "pathIssue": pathIssue.map(AIJSON.string) ?? .null,
        ]
    }

    private func pathLookup(bin: URL) -> (onPath: Bool, shadowed: Bool) {
        var onPath = false
        var shadowed = false
        for item in searchPath.split(separator: Self.separator, omittingEmptySubsequences: false) {
            guard (String(item) as NSString).isAbsolutePath else { shadowed = true; continue }
            let dir = URL(fileURLWithPath: String(item), isDirectory: true)
            if dir.path == bin.path { onPath = true; break }
            if fs.occupied(dir.appendingPathComponent(Self.name)) { shadowed = true }
        }
        return (onPath, shadowed)
    }

    public func perform(_ action: Action) throws -> AIJSON {
        let validHome = home.isFileURL && !home.path.utf8.contains(0) && home.pathComponents.count > 1
        let validExecutable = executable.isFileURL && executable.lastPathComponent == Self.product
            && !executable.path.utf8.contains(0)
        guard validHome && validExecutable else {
            if action == .health {
                let lookup = validHome
                    ? pathLookup(bin: home.appendingPathComponent(".local/bin", isDirectory: true))
                    : (onPath: false, shadowed: false)
                return Self.healthReport(installed: false, available: false, onPath: lookup.onPath,
                                         shadowed: lookup.shadowed, pathIssue: Self.unsafePath.reason)
            }
            throw Self.unsafePath
        }
        let available = fs.available(executable)
        if action == .install && !available { throw AIDenial(code: .unavailable, reason: "cli_binary_missing_or_untrusted") }
        let installed: Bool
        let pathIssue: String?
        if action == .health {
            switch fs.inspect(home: home, executable: executable) {
            case .installed:
                installed = true
                pathIssue = nil
            case .notInstalled:
                installed = false
                pathIssue = nil
            case .issue(let reason):
                installed = false
                pathIssue = reason
            }
        } else {
            installed = try fs.update(home: home, executable: executable, action: action)
            pathIssue = nil
        }
        let lookup = pathLookup(bin: home.appendingPathComponent(".local/bin", isDirectory: true))
        return Self.healthReport(installed: installed, available: available, onPath: lookup.onPath,
                                 shadowed: lookup.shadowed, pathIssue: pathIssue)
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

    public func inspect(home: URL, executable: URL) -> AICLIPathStatus {
        Self.serial.lock()
        defer { Self.serial.unlock() }
        return (try? execute(home: home, executable: executable, action: .health)) ?? .issue(AICLIPath.unsafePath.reason)
    }

    public func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool {
        Self.serial.lock()
        defer { Self.serial.unlock() }
        switch try execute(home: home, executable: executable, action: action) {
        case .installed:
            return true
        case .notInstalled:
            return false
        case .issue:
            if action == .health { return false }
            throw AICLIPath.unsafePath
        }
    }

    private func execute(home: URL, executable: URL, action: AICLIPath.Action) throws -> AICLIPathStatus {
        let refused = AICLIPath.unsafePath
        func reject(_ issue: String) throws -> AICLIPathStatus {
            if action == .health { return .issue(issue) }
            throw refused
        }
        #if os(Windows)
        let fm = FileManager.default
        var parent = home
        guard ordinary(parent, directory: true) else { return try reject("unsafe_directory") }
        for name in [".local", "bin"] {
            parent.appendPathComponent(name, isDirectory: true)
            if !occupied(parent) {
                guard action == .install else { return .notInstalled }
                try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            }
            guard ordinary(parent, directory: true) else { return try reject("unsafe_directory") }
        }
        let item = parent.appendingPathComponent(AICLIPath.name)
        if occupied(item) {
            let attributes = item.path.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
            let isReparsePoint = attributes != DWORD.max && (attributes & 0x400) != 0
            guard isReparsePoint else { return try reject("occupied_by_file") }
            guard let target = try? fm.destinationOfSymbolicLink(atPath: item.path),
                  sameWindowsTarget(target, as: executable) else { return try reject("stale_or_foreign_symlink") }
            if action == .uninstall {
                let deleted: Bool = item.path.withCString(encodedAs: UTF16.self) { DeleteFileW($0) }
                guard deleted else { throw refused }
                return .notInstalled
            }
            return .installed
        }
        if action != .install { return .notInstalled }
        // 不提权。系统未允许当前用户创建符号链接时直接失败。
        try fm.createSymbolicLink(atPath: item.path, withDestinationPath: executable.path)
        return .installed
        #else
        guard home.resolvingSymlinksInPath().path == home.path else { return try reject("unsafe_directory") }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(home.path, flags)
        guard root >= 0 else { return try reject("unsafe_directory") }
        var handle = FileHandle(fileDescriptor: root, closeOnDealloc: true)
        defer { try? handle.close() }
        for child in [".local", "bin", ""] {
            let directory = handle.fileDescriptor
            var info = stat()
            guard fstat(directory, &info) == 0 else { return try reject("unsafe_directory") }
            guard info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
                return try reject("insecure_directory_permissions")
            }
            if child.isEmpty { break }
            var next = openat(directory, child, flags)
            if next < 0 && errno == ENOENT {
                guard action == .install else { return .notInstalled }
                guard mkdirat(directory, child, 0o700) == 0 else { throw refused }
                next = openat(directory, child, flags)
            }
            guard next >= 0 else { return try reject("unsafe_directory") }
            try? handle.close()
            handle = FileHandle(fileDescriptor: next, closeOnDealloc: true)
        }
        let directory = handle.fileDescriptor
        let name = AICLIPath.name
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlinkat(directory, name, &buffer, 4096)
        if count >= 0 {
            guard count < buffer.count, buffer.prefix(count).map({ UInt8(bitPattern: $0) }).elementsEqual(executable.path.utf8)
            else { return try reject("stale_or_foreign_symlink") }
            if action == .uninstall {
                guard unlinkat(directory, name, 0) == 0 else { throw refused }
                return .notInstalled
            }
            return .installed
        }
        let readlinkError = errno
        if readlinkError == ENOENT {
            guard action == .install else { return .notInstalled }
            guard symlinkat(executable.path, directory, name) == 0 else { throw refused }
            return .installed
        }
        if readlinkError == EINVAL {
            return try reject("occupied_by_file")
        }
        return try reject("unsafe_cli_path")
        #endif
    }

    #if os(Windows)
    private func ordinary(_ url: URL, directory: Bool) -> Bool {
        let attributes = url.path.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        return attributes != DWORD.max && attributes & 0x400 == 0 && (attributes & 0x10 != 0) == directory
    }

    /// Windows 上 createSymbolicLink 写入反斜杠路径，destinationOfSymbolicLink 可能带 \\?\ 或 \??\ 前缀；
    /// 仅统一前缀与分隔符，不折叠 .. 也不接受相对路径。
    private func sameWindowsTarget(_ target: String, as executable: URL) -> Bool {
        func normalize(_ raw: String) -> String {
            var value = raw
            if value.hasPrefix("\\\\?\\") || value.hasPrefix("\\??\\") {
                value.removeFirst(4)
            }
            value = value.replacingOccurrences(of: "\\", with: "/")
            if value.count >= 3, value.first == "/",
               value[value.index(after: value.startIndex)].isLetter,
               value[value.index(value.startIndex, offsetBy: 2)] == ":" {
                value.removeFirst()
            }
            return value
        }
        return normalize(target).utf8.elementsEqual(normalize(executable.path).utf8)
    }
    #endif
}
