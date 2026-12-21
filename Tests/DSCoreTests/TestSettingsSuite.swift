import Foundation

// MARK: 测试专用 UserDefaults suite（2026-11-29）
//
// 测试里的隔离 suite 一律从这里创建：统一命名并登记，进程结束前由 deleteAll() 统一删除。
// 过去各用例自己 `UserDefaults(suiteName:)` 再 `removePersistentDomain`——键清空了，
// ~/Library/Preferences 下的空 plist 却一个个留在磁盘上（清理前已累积一万余个）。
// DSCoreTests 与 MatchSticksDriverStaionUITests 各有一份内容相同的本文件，修改时两份同步。

enum TestSettingsSuite {
    private static let lock = NSLock()
    private static var registered: [String] = []

    struct Handle {
        let name: String
        let defaults: UserDefaults
        func delete() { TestSettingsSuite.delete(name) }
    }

    /// 新建一个带唯一后缀的隔离 suite，例如 prefix = "org.ghfrc.driverstation.test.uitests"。
    static func make(_ prefix: String) -> Handle {
        let name = register(prefix)
        return Handle(name: name, defaults: UserDefaults(suiteName: name)!)
    }

    /// 只登记名字并返回：用于把 suite 名交给被测代码的路径（环境变量、DSModel.resolvedSettingsDefaults）。
    static func register(_ prefix: String) -> String {
        let name = prefix + "." + UUID().uuidString
        lock.lock()
        registered.append(name)
        lock.unlock()
        return name
    }

    /// cfprefsd 落盘 suite 的目录。macOS 上按登录身份取：测试进程跑在替身家目录（CFFIXED_USER_HOME，
    /// 见 scripts/ui-test-data-isolation.sh）里时，CF 眼里的家目录是替身，cfprefsd 却照旧把 plist 写到
    /// 真实的偏好目录——拿替身去删，删不到，空 plist 就留下来了。
    private static let preferencesDirectory: URL = {
        #if os(macOS)
        var record = passwd()
        var buffer = [CChar](repeating: 0, count: 4096)
        var found: UnsafeMutablePointer<passwd>? = nil
        if getpwuid_r(getuid(), &record, &buffer, buffer.count, &found) == 0,
           let found, let directory = found.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
                .appendingPathComponent("Library/Preferences", isDirectory: true)
        }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences", isDirectory: true)
    }()

    static func plistURL(for name: String) -> URL {
        preferencesDirectory.appendingPathComponent("\(name).plist")
    }

    /// 删除一个 suite 的全部值；macOS 上同时删掉它的 plist 文件。
    static func delete(_ name: String) {
        guard let defaults = UserDefaults(suiteName: name) else { return }
        defaults.removePersistentDomain(forName: name)
        #if os(macOS)
        // 只靠进程内这套删不干净：removePersistentDomain 只清空键，cfprefsd 会在几秒后把空 plist
        // 写（回）磁盘——先同步再删文件也挡不住（实测进程退出 9 秒后复现）。`defaults delete` 由独立
        // 进程经 cfprefsd 删除整个域，之后不再回写（test-ui.sh 一直这样清理，历史零残留）；它同样会
        // 留下一个空 plist，所以最后再删一次文件。
        CFPreferencesSynchronize(name as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["delete", name]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil { process.waitUntilExit() }
        try? FileManager.default.removeItem(at: plistURL(for: name))
        #endif
    }

    /// 进程结束前调用：删除全部已登记的 suite，返回 plist 仍留在磁盘上的名字。
    @discardableResult
    static func deleteAll() -> [String] {
        lock.lock()
        let names = registered
        registered.removeAll()
        lock.unlock()
        var left: [String] = []
        for name in names {
            delete(name)
            if FileManager.default.fileExists(atPath: plistURL(for: name).path) { left.append(name) }
        }
        return left
    }
}
