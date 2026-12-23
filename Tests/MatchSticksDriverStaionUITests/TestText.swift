import Foundation
import DSCore

private var testEnglishTableLoaded = false
private var testTextProblems: [String] = []

private let pinnedEnglish: [String: String] = [
    "未连接机器人": "No Robot Connection",
    "急停已锁定": "E-Stop Latched",
    "已失能": "Disabled",
    "等待机器人使能": "Waiting for Robot to Enable",
    "已使能 · %@": "Enabled · %@",
    "等待机器人失能": "Waiting for Robot to Disable",
    "控制已冻结": "Controls Frozen",
    "电池欠压": "Battery Brownout",
    "正在寻找机器人": "Searching for Robot",
    "机器人仍报告急停；请重启机器人程序，或在 roboRIO 上重启控制器（Reboot）以解除急停锁存。": "The robot still reports E-Stop. Restart robot code, or reboot the roboRIO controller (Reboot) to clear the E-Stop latch.",
    "急停已锁定；复位将请求重启机器人程序。": "E-Stop latched; resetting will request a robot code restart.",
    "界面心跳异常，使能输出已冻结。": "UI heartbeat abnormal; enable output is frozen.",
    "先在「连接」页配置机器人。": "Configure the robot on the Connection page first.",
    "机器人使能中——重启会中断控制包，先失能": "Robot enabled — restarting would interrupt control packets; disable first",
    "通信活跃（已连接机器人）——重启会中断控制包，先断开连接": "Comms active (robot connected) — restarting would interrupt control packets; disconnect first",
    "急停锁存中——复位急停后才可重启更新": "E-Stop latched — reset E-Stop before restarting to update",
    "驾驶台状态未接入（安全门保守阻断）": "Driver station state not wired (safety gate blocking conservatively)",
    "已应用手动地址 %@：该地址指向本机，而非真实机器人；自动发现已关闭，仅向该地址发送。": "Manual address %@ applied: this address points to this Mac, not a real robot; auto-discovery is off and traffic goes only to this address.",
    "已应用手动地址 %@：自动发现已关闭，仅向该地址发送。": "Manual address %@ applied: auto-discovery is off; traffic goes only to this address.",
]

private func recordTestTextProblem(_ problem: String) {
    if !testTextProblems.contains(problem) { testTextProblems.append(problem) }
}

@MainActor
func probeEnglishTable() {
    let previousMode = LanguageManager.shared.mode
    LanguageManager.shared.setMode(.english)
    testEnglishTableLoaded = tr("跟随系统") == "Follow System"
    LanguageManager.shared.setMode(previousMode)
    print("UIStateTests: 语言模式=\(previousMode.rawValue)，生效语言=\(LanguageManager.shared.currentEffective.rawValue)，真实英文表\(testEnglishTableLoaded ? "已加载" : "未加载")")
    if ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"] != nil && !testEnglishTableLoaded {
        recordTestTextProblem("指定了 DSCORE_RESOURCE_BUNDLE，但真实英文表没有加载")
    }
}

func tx(_ key: String, _ args: CVarArg...) -> String {
    guard LanguageManager.shared.currentEffective == .english && testEnglishTableLoaded else {
        return args.isEmpty ? key : String(format: key, arguments: args)
    }
    let translated = tr(key)
    guard translated != key else {
        recordTestTextProblem("英文资源缺少键：\(key)")
        return "<缺少英文译文：\(key)>"
    }
    if let pinned = pinnedEnglish[key], translated != pinned {
        recordTestTextProblem("承重英文译文不一致：\(key)：期望 \(pinned)，实际 \(translated)")
    }
    return args.isEmpty ? translated : String(format: translated, arguments: args)
}

func testFixtureText(_ chinese: String, _ english: String) -> String {
    LanguageManager.shared.currentEffective == .english && testEnglishTableLoaded ? english : chinese
}

func txPrefix(_ key: String) -> String {
    let marker = "__MATCHSTICKS_TEST_TEXT_PREFIX_MARKER__"
    let expanded = tx(key, marker)
    guard let range = expanded.range(of: marker) else {
        recordTestTextProblem("无法从格式键取前缀：\(key)")
        return "<无法取前缀：\(key)>"
    }
    let prefix = String(expanded[..<range.lowerBound])
    guard !prefix.isEmpty else {
        recordTestTextProblem("格式键的断言前缀为空：\(key)")
        return "<空前缀：\(key)>"
    }
    return prefix
}

func drainTestTextProblems() -> [String] {
    defer { testTextProblems.removeAll() }
    return testTextProblems
}
