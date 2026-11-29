import Foundation

// MARK: 测试套件自身的清理契约（2026-11-29）
//
// 锁定「删除测试 suite 必须连它的 plist 一起删掉」；整轮运行结束后 main.swift 还会用 deleteAll()
// 核对零残留。

private func suitePollUntil(_ condition: () -> Bool, timeout: TimeInterval = 3) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    return condition()
}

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
}
