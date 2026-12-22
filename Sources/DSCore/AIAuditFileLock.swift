import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif

/// 审计目录的操作系统文件锁。独立打开的文件描述符在同一进程内也参与互斥；进程退出由系统释放锁。
final class AIAuditFileLock {
    enum Mode {
        case shared
        case exclusive
    }

    enum Failure: Error {
        case busy
        case lock
        case unlock
    }

    let url: URL
    #if os(Windows)
    private let handle: UnsafeMutableRawPointer?
    #else
    private let fd: Int32
    #endif
    private var locked = false

    init(url: URL, directory: URL) throws {
        self.url = url
        guard !AISafePath.isSymbolicLink(url) else { throw AIAuditLog.Failure.symbolicLinkRejected(url.path) }
        guard AISafePath.contained(url, within: directory) else { throw AIAuditLog.Failure.escapesDirectory(url.path) }
        if FileManager.default.fileExists(atPath: url.path), !AISafePath.isRegularFile(url) {
            throw AIAuditLog.Failure.notRegularFile(url.path)
        }
        #if os(Windows)
        let opened: UnsafeMutableRawPointer? = url.path.withCString(encodedAs: UTF16.self) { wide in
            CreateFileW(wide, Self.genericRead | Self.genericWrite, Self.fileShareRead | Self.fileShareWrite,
                        nil, Self.openAlways, Self.fileAttributeNormal | Self.fileFlagOpenReparsePoint, nil)
        }
        guard !Self.isInvalid(opened) else { throw AIAuditLog.Failure.cannotOpen(url.path) }
        var information = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(opened, &information), GetFileType(opened) == Self.fileTypeDisk else {
            CloseHandle(opened)
            throw AIAuditLog.Failure.cannotOpen(url.path)
        }
        guard information.dwFileAttributes & Self.fileAttributeDirectory == 0 else {
            CloseHandle(opened)
            throw AIAuditLog.Failure.notRegularFile(url.path)
        }
        guard information.dwFileAttributes & Self.fileAttributeReparsePoint == 0 else {
            CloseHandle(opened)
            throw AIAuditLog.Failure.notRegularFile(url.path)
        }
        handle = opened
        #else
        let opened = url.path.withCString { path in
            open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        }
        guard opened >= 0 else { throw AIAuditLog.Failure.cannotOpen(url.path) }
        var information = stat()
        guard fstat(opened, &information) == 0 else {
            Self.closeFile(opened)
            throw AIAuditLog.Failure.cannotOpen(url.path)
        }
        guard information.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            Self.closeFile(opened)
            throw AIAuditLog.Failure.notRegularFile(url.path)
        }
        fd = opened
        #endif
    }

    deinit {
        #if os(Windows)
        if locked {
            var overlapped = OVERLAPPED()
            _ = UnlockFileEx(handle, 0, DWORD.max, DWORD.max, &overlapped)
        }
        if !Self.isInvalid(handle) { CloseHandle(handle) }
        #else
        if locked { _ = flock(fd, LOCK_UN) }
        Self.closeFile(fd)
        #endif
    }

    func acquire(_ mode: Mode, nonBlocking: Bool = false) throws {
        guard !locked else { throw Failure.lock }
        #if os(Windows)
        var overlapped = OVERLAPPED()
        var flags: DWORD = mode == .exclusive ? Self.lockfileExclusive : 0
        if nonBlocking { flags |= Self.lockfileFailImmediately }
        guard LockFileEx(handle, flags, 0, DWORD.max, DWORD.max, &overlapped) else {
            let error = GetLastError()
            if nonBlocking && (error == Self.errorLockViolation || error == Self.errorSharingViolation) {
                throw Failure.busy
            }
            throw Failure.lock
        }
        #else
        var operation = mode == .exclusive ? LOCK_EX : LOCK_SH
        if nonBlocking { operation |= LOCK_NB }
        while flock(fd, operation) != 0 {
            if nonBlocking && errno == EWOULDBLOCK { throw Failure.busy }
            if errno == EINTR { continue }
            throw Failure.lock
        }
        #endif
        locked = true
    }

    func unlock() throws {
        guard locked else { return }
        #if os(Windows)
        var overlapped = OVERLAPPED()
        guard UnlockFileEx(handle, 0, DWORD.max, DWORD.max, &overlapped) else { throw Failure.unlock }
        #else
        guard flock(fd, LOCK_UN) == 0 else { throw Failure.unlock }
        #endif
        locked = false
    }

    #if !os(Windows)
    private static func closeFile(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #elseif canImport(Glibc)
        _ = Glibc.close(fd)
        #elseif canImport(Musl)
        _ = Musl.close(fd)
        #endif
    }
    #endif

    #if os(Windows)
    private static let genericRead: DWORD = 0x8000_0000
    private static let genericWrite: DWORD = 0x4000_0000
    private static let fileShareRead: DWORD = 0x0000_0001
    private static let fileShareWrite: DWORD = 0x0000_0002
    private static let openAlways: DWORD = 4
    private static let fileAttributeNormal: DWORD = 0x0000_0080
    private static let fileAttributeDirectory: DWORD = 0x0000_0010
    private static let fileAttributeReparsePoint: DWORD = 0x0000_0400
    private static let fileFlagOpenReparsePoint: DWORD = 0x0020_0000
    private static let fileTypeDisk: DWORD = 0x0000_0001
    private static let lockfileExclusive: DWORD = 0x0000_0002
    private static let lockfileFailImmediately: DWORD = 0x0000_0001
    private static let errorSharingViolation: DWORD = 32
    private static let errorLockViolation: DWORD = 33

    private static func isInvalid(_ handle: UnsafeMutableRawPointer?) -> Bool {
        guard let handle else { return true }
        return UInt(bitPattern: handle) == UInt.max
    }
    #endif
}
