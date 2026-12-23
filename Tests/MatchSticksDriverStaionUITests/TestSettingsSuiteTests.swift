import Foundation

// MARK: 测试套件自身的清理契约（2026-11-29；2026-12-23 补登记簿与退出路径，#387）
//
// 锁定「删除测试 suite 必须连它的 plist 一起删掉」；整轮运行结束后 main.swift 还会用 deleteAll()
// 核对零残留。#387 起还锁定进程外清理赖以成立的三件事：登记簿记下每一个 suite、属主进程还在的登记簿
// 别人不动、属主已经不在的登记簿连 suite 一起被清掉；并用真的子进程验证被信号打断与被 kill -9 两条路
//（子进程入口 suiteLifecycleChild，由 main.swift 认 --suite-lifecycle-child 参数）。

private func suitePollUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    return condition()
}

#if os(macOS)
private let ledgerProbePrefix = "org.ghfrc.driverstation.test.uitests.ledgerprobe"
private let ledgerChildPrefix = "org.ghfrc.driverstation.test.uitests.ledgerchild"

private func suitePlistExists(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: TestSettingsSuite.plistURL(for: name).path)
}

private func suitePlistPath(_ name: String) -> String {
    TestSettingsSuite.plistURL(for: name).path
}

/// 在登记簿目录里放一份登记簿，内容是给出的名字，每行一个。
private func writeLedgerFile(named entry: String, names: [String]) throws -> URL {
    let directory = TestSettingsSuite.ledgerDirectory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(entry)
    try (names.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    return url
}

/// 肯定已经不在的属主进程号：起一个立刻退出的子进程，用它的号。
private func deadProcessIdentifier() -> pid_t? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let identifier = process.processIdentifier
    process.waitUntilExit()
    return identifier
}

/// 子进程入口：登记 3 个 suite、各写一个值，等它们落盘后在 stderr 上报告（不缓冲，父进程立刻看得到），
/// 然后挂住等父进程发信号。
func suiteLifecycleChild() -> Never {
    let names = (0..<3).map { _ in TestSettingsSuite.register(ledgerChildPrefix) }
    for name in names { UserDefaults(suiteName: name)!.set("child", forKey: "matchsticks.ledgerChild") }
    _ = suitePollUntil { names.allSatisfy(suitePlistExists) }
    let report = "CHILD-LEDGER \(TestSettingsSuite.currentLedgerPath ?? "") CHILD-SUITES \(names.joined(separator: " "))\n"
    FileHandle.standardError.write(Data(report.utf8))
    while true { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
}

/// 收集子进程 stderr 的小缓冲：readabilityHandler 在后台线程上跑，取用加锁。
private final class ChildReport: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    func append(_ data: Data) {
        lock.lock()
        text += String(decoding: data, as: UTF8.self)
        lock.unlock()
    }
    var snapshot: String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}

private struct ChildSuites {
    let ledger: String
    let names: [String]
}

/// 起一个子进程，等它报告登记好的 suite。环境里去掉调用方给的登记簿路径，子进程用它自己默认的那一份。
@MainActor
private func launchSuiteChild(check: @MainActor (@autoclosure () -> Bool, String) -> Void) -> (Process, ChildSuites)? {
    let process = Process()
    let report = ChildReport()
    let pipe = Pipe()
    pipe.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if !data.isEmpty { report.append(data) }
    }
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = ["--suite-lifecycle-child"]
    var environment = ProcessInfo.processInfo.environment
    environment.removeValue(forKey: "MATCHSTICKS_DRIVER_STAION_TEST_SUITE_LEDGER")
    process.environment = environment
    process.standardError = pipe
    process.standardOutput = FileHandle.nullDevice
    do { try process.run() } catch {
        check(false, "ledger child: 子进程启动失败（\(error.localizedDescription)）")
        return nil
    }
    var suites: ChildSuites?
    let deadline = Date().addingTimeInterval(30)
    repeat {
        if let line = report.snapshot.split(separator: "\n").first(where: { $0.hasPrefix("CHILD-LEDGER ") }) {
            let fields = line.split(separator: " ").map(String.init)
            if let suitesIndex = fields.firstIndex(of: "CHILD-SUITES"), fields.count >= suitesIndex + 1 {
                suites = ChildSuites(ledger: fields[1], names: Array(fields[(suitesIndex + 1)...]))
            }
        }
        if suites == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    } while suites == nil && process.isRunning && Date() < deadline
    guard let suites else {
        check(false, "ledger child: 30 秒内子进程没有报告登记好的 suite")
        if process.isRunning { process.terminate() }
        return nil
    }
    return (process, suites)
}

@MainActor
private func waitForExit(_ process: Process, timeout: TimeInterval) {
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
}

@MainActor
private func suiteLedgerTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // ① 登记簿：登记过的名字都在里面，一行一个
    let names = (0..<3).map { _ in TestSettingsSuite.register(ledgerProbePrefix) }
    for name in names { UserDefaults(suiteName: name)!.set("probe", forKey: "matchsticks.ledgerProbe") }
    let ledgerPath = TestSettingsSuite.currentLedgerPath ?? ""
    check(!ledgerPath.isEmpty, "ledger: 登记过 suite 之后有登记簿")
    let ledgerText = (try? String(contentsOf: URL(fileURLWithPath: ledgerPath), encoding: .utf8)) ?? ""
    let ledgerLines = Set(ledgerText.split(separator: "\n").map(String.init))
    check(names.allSatisfy(ledgerLines.contains), "ledger: 每个登记过的 suite 名都在登记簿里")

    // ② 名字规矩：进程外清理只认测试前缀
    check(TestSettingsSuite.isDeletableName("org.ghfrc.driverstation.test.uitests.A-B_0.1"), "ledger: 测试前缀的名字可清理")
    check(!TestSettingsSuite.isDeletableName("org.ghfrc.driverstation"), "ledger: 正式设置域不算测试 suite")
    check(!TestSettingsSuite.isDeletableName("org.ghfrc.driverstation.test"), "ledger: 只有前缀、没有名字的不算")
    check(!TestSettingsSuite.isDeletableName("org.ghfrc.driverstation.test.x/y"), "ledger: 带路径分隔符的名字不算")

    // ③ 别人的登记簿：属主还活着的不动；属主已经不在的，列在里面的测试 suite 被删、别的域不碰、登记簿文件一并删。
    //    decoy 与 foreign 不经 cfprefsd，直接放一个普通文件：本用例不在偏好目录里留下任何非测试 suite 的域
    let liveName = TestSettingsSuite.register(ledgerProbePrefix)
    UserDefaults(suiteName: liveName)!.set("probe", forKey: "matchsticks.ledgerProbe")
    let decoy = "org.ghfrc.driverstation.decoy387"
    let foreignName = ledgerProbePrefix + ".foreign." + UUID().uuidString
    let emptyPlist = Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict/></plist>\n".utf8)
    _ = suitePollUntil { suitePlistExists(liveName) }
    let liveLedger = try? writeLedgerFile(named: "suites-\(getpid())-Live00", names: [liveName, decoy])
    let deadLedger: URL? = deadProcessIdentifier().flatMap { try? writeLedgerFile(named: "suites-\($0)-Dead00", names: [foreignName, decoy, "not a suite name"]) }
    if let liveLedger, let deadLedger {
        check(FileManager.default.createFile(atPath: suitePlistPath(decoy), contents: emptyPlist)
                  && FileManager.default.createFile(atPath: suitePlistPath(foreignName), contents: emptyPlist),
              "ledger: 替身文件已放好")
        TestSettingsSuite.sweepOrphanedLedgers()
        check(!suitePlistExists(foreignName), "ledger: 属主已经不在的登记簿里列的 suite 被删掉")
        check(!FileManager.default.fileExists(atPath: deadLedger.path), "ledger: 清掉的登记簿文件一并删除")
        check(suitePlistExists(liveName), "ledger: 属主还活着的登记簿里的 suite 不动")
        check(FileManager.default.fileExists(atPath: liveLedger.path), "ledger: 属主还活着的登记簿文件不动")
        check(FileManager.default.fileExists(atPath: suitePlistPath(decoy)), "ledger: 不带测试前缀的域不碰")
        try? FileManager.default.removeItem(at: liveLedger)
    } else {
        check(false, "ledger: 替身登记簿没放好")
    }
    try? FileManager.default.removeItem(atPath: suitePlistPath(decoy))
    try? FileManager.default.removeItem(atPath: suitePlistPath(foreignName))

    // ④ 真的子进程，挂住期间收到 TERM：自己把 suite 删干净，以 143 退出，自己建的登记簿也删掉
    if let (process, child) = launchSuiteChild(check: check) {
        kill(process.processIdentifier, SIGTERM)
        waitForExit(process, timeout: 15)
        check(!process.isRunning && process.terminationReason == .exit && process.terminationStatus == 143,
              "ledger child: 被 TERM 打断后以 143 退出（实际 \(process.isRunning ? "还在跑" : "状态 \(process.terminationStatus)，原因 \(process.terminationReason == .exit ? "exit" : "signal")")）")
        check(child.names.allSatisfy { !suitePlistExists($0) }, "ledger child: 被 TERM 打断后没有 suite 留在盘上")
        check(!FileManager.default.fileExists(atPath: child.ledger), "ledger child: 被 TERM 打断后自己建的登记簿一并删除")
    }

    // ⑤ 真的子进程，被 kill -9：什么都来不及删；登记簿留下，父进程清扫之后 suite 与登记簿都没了
    if let (process, child) = launchSuiteChild(check: check) {
        kill(process.processIdentifier, SIGKILL)
        waitForExit(process, timeout: 15)
        check(!process.isRunning && process.terminationReason == .uncaughtSignal && process.terminationStatus == 9,
              "ledger child: 被 kill -9 带走（实际 \(process.isRunning ? "还在跑" : "状态 \(process.terminationStatus)")）")
        check(child.names.allSatisfy(suitePlistExists), "ledger child: 被 kill -9 之后 suite 还在盘上（没人来得及删）")
        check(FileManager.default.fileExists(atPath: child.ledger), "ledger child: 被 kill -9 之后登记簿还在")
        TestSettingsSuite.sweepOrphanedLedgers()
        check(child.names.allSatisfy { !suitePlistExists($0) }, "ledger child: 清扫之后 suite 没了")
        check(!FileManager.default.fileExists(atPath: child.ledger), "ledger child: 清扫之后登记簿也没了")
    }
}
#endif

@MainActor
func testSettingsSuiteTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let suite = TestSettingsSuite.make("org.ghfrc.driverstation.test.uitests.suite-cleanup")
    suite.defaults.set("probe", forKey: "matchsticks.suiteProbe")
    #if os(macOS)
    let plist = TestSettingsSuite.plistURL(for: suite.name).path
    check(suitePollUntil { FileManager.default.fileExists(atPath: plist) }, "test suite write reaches its plist on disk")
    #endif
    suite.delete()
    #if os(macOS)
    check(suitePollUntil { !FileManager.default.fileExists(atPath: plist) }, "deleting a test suite removes its plist file")
    #endif
    check(UserDefaults(suiteName: suite.name)?.string(forKey: "matchsticks.suiteProbe") == nil,
          "deleting a test suite removes its stored values")
    #if os(macOS)
    suiteLedgerTests(check)
    #endif
}
