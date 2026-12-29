// MARK: 中英双语（Localization.swift / WebUIServer ?lang=）行为测试
//
// 覆盖：system 模式语言解析与回退、手动覆盖立即生效、en 表真实加载（Bundle.module 资源链路）、
// 格式键与 %% 字面百分号、未命中回退中文键、WebUI 首页双语与 ?lang= 覆盖。

import Foundation
#if DEBUG
@testable import DSCore
#else
import DSCore
#endif

func languageResolveTests() {
    check(LanguageManager.resolve(mode: .chinese, preferred: ["ja-JP"]) == .chinese, "手动中文优先于系统语言")
    check(LanguageManager.resolve(mode: .english, preferred: ["zh-Hans-CN"]) == .english, "手动英文优先于系统语言")
    check(LanguageManager.resolve(mode: .system, preferred: ["zh-Hans-CN", "en-US"]) == .chinese, "system: zh-Hans → 中文")
    check(LanguageManager.resolve(mode: .system, preferred: ["zh-Hant-TW"]) == .chinese, "system: zh-Hant → 中文")
    check(LanguageManager.resolve(mode: .system, preferred: ["en-US"]) == .english, "system: en → 英文")
    check(LanguageManager.resolve(mode: .system, preferred: ["ja-JP"]) == .english, "system: 其他语言回退英文")
    check(LanguageManager.resolve(mode: .system, preferred: []) == .english, "system: 空列表回退英文")
}

func languageManagerTests() {
    let m = LanguageManager()
    check(m.mode == .system, "初始跟随系统")
    m.setMode(.english)
    check(m.currentEffective == .english && m.effective == .english, "切英文立即生效（快照与发布值同步）")
    m.setMode(.english) // 幂等
    check(m.effective == .english, "重复设置幂等")
    m.setMode(.chinese)
    check(m.effective == .chinese, "切回中文立即生效")
}

/// 经 shared 实例走完整链路（含 Bundle.module en 表加载——资源未进 bundle 时此处失败）
func enTableTests() {
    LanguageManager.shared.setMode(.english)
    defer { LanguageManager.shared.setMode(.system) }
    check(tr("使能") == "Enable", "en 表基本键")
    check(tr("急停已锁定") == "E-Stop Latched", "en 表状态键（FRC 术语）")
    check(tr("设置") == "Settings", "en 表设置页标题")
    check(tr("连接") == "Connection", "en 表连接页标题")
    check(tr("通用") == "General", "en 表设置页通用分组")
    check(tr("配置机器人连接目标，或启动本机模拟器。") == "Configure the robot connection or start the local simulator.", "en 表连接页副标题")
    check(tr("先在「连接」页配置机器人。") == "Configure the robot on the Connection page first.", "en 表连接引导")
    check(tr("槽位 %d", 3) == "Slot 3", "en 表格式键 %d")
    check(tr("已使能 · %@", "Teleoperated") == "Enabled · Teleoperated", "en 表格式键 %@")
    check(tr("不存在键＿本地化测试") == "不存在键＿本地化测试", "未命中回退中文键")
    check(tr("正在后台下载新版本 %d%%（低优先级，可忽略，不影响使用）", 50).contains("50%"), "%% 字面百分号展开")
    check(tr("控制环吞吐：%.1f Hz（tx=%d rx=%d loss=%.1f%%）", 49.95, 100, 99, 1.0).hasPrefix("Control loop throughput: 50.0 Hz"), "多参数格式键")
    check(tr("模式切换：%@", "Test") == "Mode switched to Test", "失能状态切模式的英文日志")
    check(tr("当前页审计日志加载失败，无法导出，请刷新后重试。")
          == "The current audit page failed to load and cannot be exported. Refresh and try again.",
          "#348 审计页加载失败导出阻断英文文案")
    check(tr("当前页没有可导出的审计记录。")
          == "There are no audit records on this page to export.",
          "#348 空审计页导出阻断英文文案")
    check(tr("当前展示的审计日志已因轮转或并发写入发生变化，已阻止导出；请刷新后重试。")
          == "Displayed audit records changed due to log rotation or concurrent writes. Export was blocked; refresh and try again.",
          "#348 轮转或并发写入导出阻断英文文案")
    check(tr("导出的审计日志格式无效，已阻止保存；请刷新后重试。")
          == "Exported audit data is malformed and was not saved. Refresh and try again.",
          "#348 畸形 JSONL 导出阻断英文文案")
    check(tr("拒绝使能：%@", tr("控制模式已切换为%@，请确认后重新使能。", tr("自动")))
          == "Enable denied: Control mode switched to Autonomous. Confirm and enable again.",
          "#403 模式切换拒绝使能英文文案（自动）")
    check(tr("拒绝使能：%@", tr("控制模式已切换为%@，请确认后重新使能。", tr("遥控")))
          == "Enable denied: Control mode switched to Teleoperated. Confirm and enable again.",
          "#403 模式切换拒绝使能英文文案（遥控）")
    check(tr("拒绝使能：%@", tr("控制模式已切换为%@，请确认后重新使能。", tr("测试")))
          == "Enable denied: Control mode switched to Test. Confirm and enable again.",
          "#403 模式切换拒绝使能英文文案（测试）")
    check(tr("拒绝使能：%@", tr("控制状态正在变化，请重新确认。"))
          == "Enable denied: Control state is changing. Confirm and try again.",
          "#403 控制状态变化拒绝使能英文文案")
    check(tr("拒绝使能：%@", tr("安全状态已变化，请重新确认。"))
          == "Enable denied: Safety state changed. Confirm and try again.",
          "#403 安全状态变化拒绝使能英文文案")
    check(tr("尚未连接机器人") == "Not Connected to Robot", "机器人页未连接空状态使用英文")
    check(tr("机器人输出") == "Robot Output", "动态 tr(rawValue) 来源名称：机器人输出")
    check(tr("错误与警告") == "Errors & Warnings", "动态 tr(rawValue) 来源名称：错误与警告")
    check(tr("应用事件") == "App Events", "动态 tr(rawValue) 来源名称：应用事件")
    if case .deny(let reason) = SafetyGate.evaluateEnable(.init(commConnected: false)) {
        check(reason == "No Robot Connection", "无连接时的使能拒绝原因使用英文")
    } else {
        check(false, "无连接时必须拒绝使能")
    }
    if case .deny(let reason) = SafetyGate.evaluateEnable(.init(commConnected: true, remoteEstopReported: true)) {
        check(reason == "The robot still reports E-Stop; Enable is unavailable. Restart robot code, or reboot the roboRIO controller (Reboot) to clear the E-Stop latch.",
              "远端急停拒判说明包含重启程序和 roboRIO Reboot")
    } else {
        check(false, "远端急停必须拒绝使能")
    }
    let unavailable = SafetyGate.State(commConnected: true, globalEstopReady: false)
    check(SafetyGate.evaluateEnable(unavailable) == .deny(reason:
        "Global E-Stop is unavailable. Open Permissions & Help, allow Input Monitoring, and check again."),
          "未就绪门禁提供英文授权说明")
    check(tr("无机器人连接") == "No Robot Connection", "#437 en 表含「无机器人连接」")
    check(tr("UDP 机器人直连：%@ → 网卡 %@（索引 %d）", "10.0.0.2", "en0", 3)
          == "UDP robot direct route: 10.0.0.2 → interface en0 (index 3)", "#437 en 表含「UDP 机器人直连」格式串")
    check(tr("关闭") == "Off", "#454 AI Off 档位「关闭」英文保持 Off")
    check(tr("关闭提示") == "Dismiss", "#454 AI 错误提示条关闭按钮英文为 Dismiss")
    check(tr("关闭提示") != tr("关闭"), "#454 AI 错误提示条关闭按钮与 Off 档位译文分离")
    check(tr("自动识别") == "Auto-Detect", "#463 「自动识别」英文统一为 Auto-Detect")
    check(tr("自动阶段") == "Autonomous", "#463 「自动阶段」英文统一为 Autonomous")
    check(tr("遥控阶段") == "Teleoperated", "#463 「遥控阶段」英文统一为 Teleoperated")
    check(tr("开始") == "Start", "#463 「开始」英文统一为 Start")
    check(tr("在「系统设置 → 隐私与安全性 → 输入监控」开启 MatchSticks Driver Station。点「请求输入监控权限」会打开该设置页并自动检测授权结果。若已开启仍未就绪，先选中本应用点「−」移除，再重新添加开启。")
          == "Allow MatchSticks Driver Station under System Settings → Privacy & Security → Input Monitoring. Request Input Monitoring opens that page and checks automatically once you allow it. If it is on but still not ready, remove MatchSticks Driver Station with - and add it again.",
          "#524 输入监控引导说明英文翻译正确")
    check(tr("输入监控已授权，但监听器未启动，无法使能机器人。请重新检测，必要时退出并重新打开应用。")
          == "Input Monitoring is allowed, but the listener is inactive. Robot enable is blocked. Check again, then quit and reopen the app if needed.",
          "#524 监听器未启动说明英文翻译正确")
    check(tr("输入监控自动检测超时，仍未授权；开启后请点击「重新检测」。")
          == "Automatic Input Monitoring check timed out and permission is still not granted. Turn it on and click Re-check.",
          "#528 权限仍未授予超时日志英文翻译正确")
    check(tr("输入监控自动检测超时：%@", tr("macOS 安全输入正在阻止全局停机键。请退出密码输入或关闭终端的安全键盘输入，然后重新检测。"))
          == "Automatic Input Monitoring check timed out: macOS Secure Event Input is blocking global stop keys. Leave the password field or turn off Secure Keyboard Entry in Terminal, then check again.",
          "#528 Secure Input 超时日志英文按真实原因拼接")
    check(tr("输入监控自动检测超时：%@", tr("输入监控已授权，但监听器未启动，无法使能机器人。请重新检测，必要时退出并重新打开应用。"))
          == "Automatic Input Monitoring check timed out: Input Monitoring is allowed, but the listener is inactive. Robot enable is blocked. Check again, then quit and reopen the app if needed.",
          "#528 监听器未启动超时日志英文按真实原因拼接")
    check(tr("临时连接本机") == "Temporary Local", "#543 临时连接本机徽章英文译文")
    check(tr("已临时切换为本机 127.0.0.1，停止后恢复原连接设置。")
          == "Temporarily using local 127.0.0.1; stopping restores your previous settings.",
          "#543 模拟器临时目标提示英文译文")
    check(tr("模拟器已停止，已恢复原连接设置。")
          == "Simulator stopped; previous connection settings restored.",
          "#543 模拟器停止恢复提示英文译文")
    check(tr("本机模拟器已退出（状态码 %d），已恢复原连接设置", 9)
          == "Local simulator exited (code 9); previous connection settings restored",
          "#543 模拟器异常退出恢复日志英文译文")
    LanguageManager.shared.setMode(.chinese)
    check(tr("输入监控自动检测超时：%@", "测试原因") == "输入监控自动检测超时：测试原因",
          "#528 超时原因格式键中文展开正确")
    check(SafetyGate.evaluateEnable(unavailable) == .deny(reason:
        "全局急停监听未就绪。请在「权限与帮助」开启输入监控并重新检测。"), "未就绪门禁提供中文授权说明")
    check(tr("关闭提示") == "关闭提示", "#454 AI 错误提示条关闭按钮中文为「关闭提示」")
    check(tr("在「系统设置 → 隐私与安全性 → 输入监控」开启 MatchSticks Driver Station。点「请求输入监控权限」会打开该设置页并自动检测授权结果。若已开启仍未就绪，先选中本应用点「−」移除，再重新添加开启。").hasPrefix("在「系统设置"),
          "#524 输入监控引导说明中文为原文键")
}

#if DEBUG
/// 运行时加载的英文表必须与当前源码树 en.lproj/Localizable.strings 逐键一致（防旧资源包副本、空表或解析遗漏）。
func localizationRuntimeTableTests() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let sourceURL = root.appendingPathComponent("Sources/DSCore/Resources/en.lproj/Localizable.strings")
    guard let sourceText = try? String(contentsOf: sourceURL, encoding: .utf8) else {
        check(false, "源码 en.lproj/Localizable.strings 必须可读")
        return
    }
    let expected = OpenStepStringsTable.parse(sourceText)
    check(!expected.isEmpty, "源码英文表非空")
    check(DSCoreResources.current != nil, "DSCoreResources 资源包定位成功")
    #if canImport(Darwin)
    check(DSCoreResources.libraryDirectory != nil, "DSCoreResources 能从所属镜像解析出目录（非堆指针 dladdr）")
    #endif
    let loaded = EnglishStrings.load()
    check(loaded.count == expected.count, "运行时英文表键数与源码一致（loaded \(loaded.count) vs source \(expected.count)）")
    let mismatched = expected.filter { loaded[$0.key] != $0.value }.map(\.key)
    check(mismatched.isEmpty, "运行时英文表没有缺失或与源码不一致的键（前 5 个：\(mismatched.prefix(5))）")
    check(loaded["无机器人连接"] == "No Robot Connection"
          && loaded["UDP 机器人直连：%@ → 网卡 %@（索引 %d）"] == "UDP robot direct route: %1$@ → interface %2$@ (index %3$d)",
          "#437 两条文案都在运行时英文表中")
}
#endif

func localizationSourceCoverageTests() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let sources = root.appendingPathComponent("Sources")
    let tableURL = root.appendingPathComponent(
        "Sources/DSCore/Resources/en.lproj/Localizable.strings"
    )
    guard let table = try? String(contentsOf: tableURL, encoding: .utf8) else {
        check(false, "英文资源表必须可读取")
        return
    }

    let entryPattern = #"^\s*"((?:\\.|[^"\\])*)"\s*="#
    let callPattern = #"\btr\(\s*"((?:\\.|[^"\\])*)""#
    let entryRegex = try! NSRegularExpression(
        pattern: entryPattern, options: [.anchorsMatchLines]
    )
    let callRegex = try! NSRegularExpression(pattern: callPattern)
    let tableRange = NSRange(table.startIndex..., in: table)
    let englishKeys = Set(entryRegex.matches(in: table, range: tableRange).map {
        String(table[Range($0.range(at: 1), in: table)!])
    })

    var missing: [String] = []
    let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
    for case let file as URL in files! where file.pathExtension == "swift" {
        guard let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
        let sourceRange = NSRange(source.startIndex..., in: source)
        for match in callRegex.matches(in: source, range: sourceRange) {
            let matchRange = Range(match.range, in: source)!
            let lineStart = source[..<matchRange.lowerBound].lastIndex(of: "\n")
                .map { source.index(after: $0) } ?? source.startIndex
            guard !source[lineStart..<matchRange.lowerBound].contains("//") else { continue }
            let key = String(source[Range(match.range(at: 1), in: source)!])
            if !englishKeys.contains(key) {
                missing.append("\(file.lastPathComponent): \(key)")
            }
        }
    }
    check(missing.isEmpty, "所有 tr 字面键均有英文翻译；缺失：\(missing)")
}

private func findStringsFilesForDuplicateCheck(in repoRoot: URL) -> [URL] {
    let skippedDirNames: Set<String> = ["node_modules", "build", "target", "DerivedData"]
    let sourcesRoot = repoRoot.appendingPathComponent("Sources", isDirectory: true)
    var stringsFiles: [URL] = []
    let fileManager = FileManager.default
    if let enumerator = fileManager.enumerator(
        at: sourcesRoot, includingPropertiesForKeys: nil, options: [], errorHandler: nil
    ) {
        for case let url as URL in enumerator {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if url.lastPathComponent.hasPrefix(".") || skippedDirNames.contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
            } else if url.pathExtension == "strings" {
                stringsFiles.append(url)
            }
        }
    }
    return stringsFiles.sorted { $0.path < $1.path }
}

private func duplicateStringKeys(in sourceText: String) -> [String] {
    var counts: [String: Int] = [:]
    for pair in OpenStepStringsTable.parsePairs(sourceText) {
        counts[pair.key, default: 0] += 1
    }
    return counts.filter { $0.value > 1 }
        .map { "\($0.key)（\($0.value) 次）" }
        .sorted()
}

/// #463 直接解析原始 .strings 源码检查重复键（不经覆盖后的字典，任何重复键即失败）。
func localizationNoDuplicateKeysTests() {
    let synthetic = """
    /* "注释键" = "a"; "注释键" = "b"; */
    // "行注释键" = "c";
    "dup" = "1";
    "dup" = "2";
    "\\u81ea\\u52a8" = "escaped";
    "自动" = "plain";
    """
    let syntheticPairs = OpenStepStringsTable.parsePairs(synthetic)
    check(!syntheticPairs.contains { $0.key == "注释键" || $0.key == "行注释键" },
          "#463 自检：注释里的键不进入条目序列")
    check(syntheticPairs.filter { $0.key == "dup" }.map(\.value) == ["1", "2"],
          "#463 自检：parsePairs 按原文顺序保留重复键")
    check(syntheticPairs.filter { $0.key == "自动" }.count == 2,
          "#463 自检：转义键与字面键归一成同一键后能识别为重复")
    let syntheticDict = OpenStepStringsTable.parse(synthetic)
    check(syntheticDict["dup"] == "2" && syntheticDict.count == syntheticPairs.count - 2,
          "#463 自检：parse 仍保持后项覆盖前项")
    check(duplicateStringKeys(in: "\"a\" = \"1\"; \"a\" = \"2\";").count == 1
          && duplicateStringKeys(in: "\"a\" = \"1\";").isEmpty,
          "#463 自检：重复键判定函数对重复返回非空、对单次返回空")

    let fileManager = FileManager.default
    let fixtureRoot = fileManager.temporaryDirectory
        .appendingPathComponent("msds-l10n-scope-\(UUID().uuidString)", isDirectory: true)
    do {
        let ownDir = fixtureRoot.appendingPathComponent("Sources/A/en.lproj", isDirectory: true)
        let thirdPartyDir = fixtureRoot.appendingPathComponent(
            "ThirdPartyVendor/Sparkle.framework/Resources/Base.lproj", isDirectory: true
        )
        let buildDir = fixtureRoot.appendingPathComponent(".build/Fake", isDirectory: true)
        try fileManager.createDirectory(at: ownDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: thirdPartyDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: buildDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: fixtureRoot) }
        let ownURL = ownDir.appendingPathComponent("Localizable.strings")
        try Data("\"ok\" = \"OK\";\n".utf8).write(to: ownURL)
        // 无 BOM 的非法 UTF-8 字节序列：任何平台都不能当 UTF-8 解码（模拟第三方 UTF-16 .strings 不应被扫入）。
        let nonUTF8 = Data([0x28, 0x81, 0xFF, 0x00, 0xFE])
        try nonUTF8.write(to: thirdPartyDir.appendingPathComponent("Sparkle.strings"))
        try nonUTF8.write(to: buildDir.appendingPathComponent("Sparkle.strings"))

        let fixtureFiles = findStringsFilesForDuplicateCheck(in: fixtureRoot)
        check(fixtureFiles.map(\.standardizedFileURL.path) == [ownURL.standardizedFileURL.path],
              "#510 扫描范围只含自有源码 Sources 下 .strings，不含第三方或 .build（实际：\(fixtureFiles.map(\.path))）")
        for file in fixtureFiles {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                check(false, "#510 合成夹具自有 .strings 可按 UTF-8 读取（\(file.lastPathComponent)）")
                continue
            }
            check(duplicateStringKeys(in: text).isEmpty, "#510 合成夹具自有 .strings 无重复键")
        }
    } catch {
        check(false, "#510 合成目录夹具构造失败：\(error)")
    }

    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let stringsFiles = findStringsFilesForDuplicateCheck(in: root)
    check(!stringsFiles.isEmpty, "#463 防呆：至少扫描到一个 .strings 文件（路径解析失败时不允许空跑判绿）")
    check(stringsFiles.contains { $0.path.hasSuffix("Sources/DSCore/Resources/en.lproj/Localizable.strings") },
          "#463 防呆：扫描范围包含 Sources/DSCore/Resources/en.lproj/Localizable.strings")

    for file in stringsFiles {
        let rel = file.path.hasPrefix(root.path + "/") ? String(file.path.dropFirst(root.path.count + 1)) : file.path
        guard let text = try? String(contentsOf: file, encoding: .utf8) else {
            check(false, "#463 \(rel) 必须可按 UTF-8 读取")
            continue
        }
        let duplicates = duplicateStringKeys(in: text)
        check(duplicates.isEmpty, "\(rel) 存在重复键：\(duplicates.joined(separator: ", "))")
    }
}

func webuiLanguageTests() {
    check(WebUIServer.indexHTML(language: .chinese).contains("本机调试与支持页"), "首页中文版文案")
    check(WebUIServer.indexHTML(language: .english).contains("Local debugging and support page"), "首页英文版文案")
    check(WebUIServer.queryLanguageOverride(["lang": "en"]) == .english, "?lang=en → 英文")
    check(WebUIServer.queryLanguageOverride(["lang": "ZH"]) == .chinese, "?lang=ZH 大小写不敏感")
    check(WebUIServer.queryLanguageOverride(["lang": "xx"]) == nil, "非法 lang 回落 App 当前语言")
    check(WebUIServer.queryLanguageOverride([:]) == nil, "缺省 lang 回落 App 当前语言")

    let (env, dir) = makeWebUITempEnv()
    defer { try? FileManager.default.removeItem(at: dir) }
    let en = WebUIServer.route(method: "GET", target: "/index.html?lang=en", headers: ["Host": "127.0.0.1:6768"], body: Data(), env: env)
    check(String(data: en.body, encoding: .utf8)?.contains("Local debugging and support page") == true, "route ?lang=en 返回英文首页")
    let zh = WebUIServer.route(method: "GET", target: "/?lang=zh", headers: ["Host": "127.0.0.1:6768"], body: Data(), env: env)
    check(String(data: zh.body, encoding: .utf8)?.contains("本机调试与支持页") == true, "route ?lang=zh 返回中文首页")
}
