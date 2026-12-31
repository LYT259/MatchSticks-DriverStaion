import Foundation

// MARK: 测试专用 UserDefaults suite（2026-11-29；2026-12-23 补登记簿与退出路径，#387）
//
// 测试里的隔离 suite 一律从这里创建：统一命名并登记，进程结束前由 deleteAll() 统一删除。
// 过去各用例自己 `UserDefaults(suiteName:)` 再 `removePersistentDomain`——键清空了，
// ~/Library/Preferences 下的空 plist 却一个个留在磁盘上（清理前已累积一万余个）。
// DSCoreTests 与 MatchSticksDriverStaionUITests 各有一份内容相同的本文件，修改时两份同步。
//
// 登记簿（macOS）：每登记一个 suite，名字同步追加到本进程专属的登记簿文件。进程崩溃、被 kill -9 时自己删不了，
// 靠它在进程外删：scripts/test-ui.sh 在宿主退出后按登记簿删；脚本自己也被 kill -9 时，下一次运行的遗留清扫
// （脚本的，或任何进程首次登记时的 sweepOrphanedLedgers）按「属主进程已经不在」认领。进程自己走到 deleteAll() 的，
// 登记簿随之删掉（调用方经 MATCHSTICKS_DRIVER_STAION_TEST_SUITE_LEDGER 指定路径的留给调用方复核）。
// 进程外清理只动登记簿里记下的名字：必须是 org.ghfrc.driverstation.test. 前缀，历史上留下的、没有登记簿的 plist 不在此列。
//
// 能做到的保证：正常结束、过滤入口、被 HUP / INT / QUIT / TERM 打断（装了 installSignalCleanup 的宿主），
// 本进程建的 suite 全部经 cfprefsd 删除并核对过；崩溃与强杀由登记簿在进程外补删。删除一律经 cfprefsd
//（`defaults delete`），之后它不再回写这个域（2026-12-23 实测：suite 写入 20 毫秒内落盘，删除后 30 秒无回写）。
// 删早了——还有活着的模型往里写——留下的 plist 由 deleteAll() 的复核与脚本的延迟复核报出来，不悄悄算干净。

enum TestSettingsSuite {
    private static let lock = NSLock()
    private static var registered: [String] = []
    private static var deleted: Set<String> = []
    #if os(macOS)
    private static var ledgerURL: URL?
    private static var ledgerKeptForCaller = false
    private static var signalSources: [DispatchSourceSignal] = []
    #endif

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
        defer { lock.unlock() }
        registered.append(name)
        #if os(macOS)
        if ledgerURL == nil {
            _ = sweepOrphanedLedgersLocked()
            openLedger()
        }
        appendToLedger(name)
        #endif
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

    /// 删除一个 suite 的全部值；macOS 上同时删掉它的 plist 文件。名字仍留在登记里，退出前还会复核一次。
    static func delete(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        deleteLocked(name)
    }

    private static func deleteLocked(_ name: String) {
        guard let defaults = UserDefaults(suiteName: name) else { return }
        deleted.insert(name)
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

    /// 进程结束前调用：删除全部已登记的 suite，返回 plist 仍留在磁盘上的名字，以及之前单独删过、
    /// 这次又出现的名字（删早了，之后还有对象往里写——同样是没清干净，要报出来）。
    /// 之后不再有进程内的清理机会：不归调用方管的登记簿在这里一并删掉。
    @discardableResult
    static func deleteAll() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var candidates: [(name: String, deletedBefore: Bool, path: String)] = []
        candidates.reserveCapacity(registered.count)
        for name in registered {
            let deletedBefore = deleted.contains(name)
            let path = plistURL(for: name).path
            if deletedBefore && !FileManager.default.fileExists(atPath: path) { continue }
            candidates.append((name, deletedBefore, path))
        }
        #if os(macOS)
        if candidates.count > 1 {
            // 先在进程内统一移除持久域并同步，再分批并行（最多 8 路）调 /usr/bin/defaults delete 经 cfprefsd 清理并删空 plist。
            var validNames: [String] = []
            validNames.reserveCapacity(candidates.count)
            for item in candidates {
                guard let defaults = UserDefaults(suiteName: item.name) else { continue }
                deleted.insert(item.name)
                defaults.removePersistentDomain(forName: item.name)
                CFPreferencesSynchronize(item.name as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                validNames.append(item.name)
            }
            let batchSize = 8
            var index = 0
            while index < validNames.count {
                let end = min(index + batchSize, validNames.count)
                var processes: [(name: String, process: Process)] = []
                processes.reserveCapacity(end - index)
                for i in index..<end {
                    let name = validNames[i]
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
                    process.arguments = ["delete", name]
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    if (try? process.run()) != nil {
                        processes.append((name, process))
                    } else {
                        try? FileManager.default.removeItem(at: plistURL(for: name))
                    }
                }
                for entry in processes {
                    entry.process.waitUntilExit()
                    try? FileManager.default.removeItem(at: plistURL(for: entry.name))
                }
                index = end
            }
        } else {
            for item in candidates { deleteLocked(item.name) }
        }
        #else
        for item in candidates { deleteLocked(item.name) }
        #endif
        var notClean: [String] = []
        for item in candidates {
            if !FileManager.default.fileExists(atPath: item.path) && !item.deletedBefore { continue }
            notClean.append(item.name)   // 删了还在盘上，或者删过之后又出现了
        }
        #if os(macOS)
        if !ledgerKeptForCaller { removeLedger() }
        #endif
        return notClean
    }

    #if os(macOS)
    /// 本进程登记簿的路径；还没登记过 suite 时为空。
    static var currentLedgerPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return ledgerURL?.path
    }

    /// 登记簿所在目录：与 scripts/ui-test-data-isolation.sh 的运行目录同一个上级，同样按 TMPDIR 算（没设就是 /tmp）。
    static var ledgerDirectory: URL {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? ""
        let root = tmp.isEmpty ? "/tmp" : tmp
        return URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent("matchsticks-driver-staion-ui-tests", isDirectory: true)
    }

    /// 调用方（scripts/test-ui.sh）指定登记簿路径时用它的，删完留给调用方复核；否则在本进程专属的路径上新建。
    /// 名字与脚本用 mktemp 建的登记簿同一个约定：suites-<pid>-<随机>，不带别的前后缀，随机段只有字母数字——
    /// 脚本的清扫与本进程的清扫都按这个样子认属主，谁的遗留对方都扫得到。
    private static func openLedger() {
        let key = "MATCHSTICKS_DRIVER_STAION_TEST_SUITE_LEDGER"
        if let path = ProcessInfo.processInfo.environment[key], !path.isEmpty {
            ledgerURL = URL(fileURLWithPath: path)
            ledgerKeptForCaller = true
            return
        }
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let url = ledgerDirectory.appendingPathComponent("suites-\(getpid())-\(suffix.prefix(16))")
        try? FileManager.default.createDirectory(at: ledgerDirectory, withIntermediateDirectories: true)
        ledgerURL = url
        ledgerKeptForCaller = false
    }

    /// 追加一行：每次打开、写完即关。登记过的名字一定先于任何崩溃落盘。
    private static func appendToLedger(_ name: String) {
        guard let path = ledgerURL?.path else { return }
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        let bytes = Array((name + "\n").utf8)
        _ = bytes.withUnsafeBufferPointer { write(descriptor, $0.baseAddress, $0.count) }
    }

    private static func removeLedger() {
        if let url = ledgerURL { try? FileManager.default.removeItem(at: url) }
        ledgerURL = nil
    }

    /// 进程外清理只认这种名字：测试前缀，后接至少一个字符，字符限于 ASCII 字母、数字、下划线、点、连字符
    ///（正式域 org.ghfrc.driverstation 没有这一段前缀，不会被当成测试 suite）。
    static func isDeletableName(_ name: String) -> Bool {
        let prefix = "org.ghfrc.driverstation.test."
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        return !rest.isEmpty && rest.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber) || character == "_" || character == "." || character == "-"
        }
    }

    /// 登记簿文件名里的属主进程号；不是 suites-<pid>-<随机> 这个样子的返回空。
    private static func ledgerOwner(_ entry: String) -> pid_t? {
        guard entry.hasPrefix("suites-") else { return nil }
        let middle = entry.dropFirst("suites-".count)
        guard let dash = middle.firstIndex(of: "-") else { return nil }
        let digits = middle[middle.startIndex..<dash]
        let random = middle[middle.index(after: dash)...]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), !random.isEmpty,
              random.allSatisfy({ $0.isASCII && $0.isLetter || $0.isNumber }) else { return nil }
        return pid_t(digits)
    }

    private static func processIsAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// 清扫属主进程已经不在的登记簿：删掉里面列出的 suite，再删登记簿文件。属主还活着的一律不动
    /// （别的会话正在跑），名字不合规矩的登记簿也不动。返回清掉的登记簿数与 suite 数。
    @discardableResult
    static func sweepOrphanedLedgers() -> (ledgers: Int, suites: Int) {
        lock.lock()
        defer { lock.unlock() }
        return sweepOrphanedLedgersLocked()
    }

    private static func sweepOrphanedLedgersLocked() -> (ledgers: Int, suites: Int) {
        var ledgers = 0
        var suites = 0
        let directory = ledgerDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return (0, 0) }
        for entry in entries.sorted() {
            guard let owner = ledgerOwner(entry), owner != getpid(), !processIsAlive(owner) else { continue }
            let url = directory.appendingPathComponent(entry)
            // 只读普通文件：别人放进来的符号链接不跟（attributesOfItem 不跟链接；macOS 上 type 是 "NSFileTypeRegular" 这样的字符串）
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attributes[.type] as? String) == FileAttributeType.typeRegular.rawValue,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for name in text.split(separator: "\n").map(String.init) where isDeletableName(name) {
                deleteLocked(name)
                suites += 1
            }
            try? FileManager.default.removeItem(at: url)
            ledgers += 1
        }
        return (ledgers, suites)
    }

    /// 可处理信号的收尾。装上之后 HUP / INT / QUIT / TERM 到达时，清理不在被信号打断的那条线程上跑，
    /// 而是在 GCD 的专用队列上跑 handler（handler 里调 deleteAll() 再 exit）；不装时信号照旧直接带走进程，
    /// 什么都来不及删。只给测试宿主装：DSCoreTests 不装，保持被信号直接带走的行为。
    static func installSignalCleanup(_ handler: @escaping @Sendable (Int32) -> Never) {
        lock.lock()
        defer { lock.unlock() }
        guard signalSources.isEmpty else { return }
        let queue = DispatchQueue(label: "org.ghfrc.driverstation.test.settings-suite-cleanup")
        for number in [SIGHUP, SIGINT, SIGQUIT, SIGTERM] {
            // 先不让信号按默认动作带走进程，再交给 GCD 的信号源
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { handler(number) }
            source.resume()
            signalSources.append(source)
        }
    }
    #endif
}
