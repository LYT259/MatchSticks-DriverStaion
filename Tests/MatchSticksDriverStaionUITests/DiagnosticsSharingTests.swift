import AppKit
import DSCore
import Network

// MARK: 共享诊断数据的应用层接线（DSModel + DiagnosticsUploader；ADR-0011 第三步）
//
// 不调用 start()（不启动控制环、不开套接字）。传输层用脚本化的假对象，时钟可注入；
// 真实的压缩与请求体在这里用系统自带的 gunzip 独立校验。

private final class FakeDiagnosticsTransport: DiagnosticsTransport {
    final class Pending: DiagnosticsCancelable {
        var cancelled = false
        func cancel() { cancelled = true }
    }

    struct Request {
        var url: URL
        var method: String?
        var contentType: String?
        var body: Data
        var task: Pending
    }

    var requests: [Request] = []
    /// 还没应答的请求：(任务, 应答回调)
    var unanswered: [(Pending, (Result<Int, Error>) -> Void)] = []
    /// 自动应答脚本；用完或为空时请求挂起，等测试手动应答
    var scripted: [Result<Int, Error>] = []

    func send(_ request: URLRequest, body: Data, completion: @escaping (Result<Int, Error>) -> Void) -> any DiagnosticsCancelable {
        let task = Pending()
        requests.append(Request(url: request.url ?? URL(fileURLWithPath: "/"), method: request.httpMethod,
                                contentType: request.value(forHTTPHeaderField: "Content-Type"), body: body, task: task))
        if !scripted.isEmpty {
            completion(scripted.removeFirst())
        } else {
            unanswered.append((task, completion))
        }
        return task
    }

    func answer(_ result: Result<Int, Error>) {
        guard !unanswered.isEmpty else { return }
        unanswered.removeFirst().1(result)
    }
}

private struct ParsedUpload {
    var manifest: [String: Any]
    var sessionText: String
}

private func parseDiagnosticsUpload(_ body: Data) -> ParsedUpload? {
    guard body.count > 4 else { return nil }
    let length = body.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
    guard body.count >= 4 + Int(length) + 20 else { return nil }
    let manifest = body.dropFirst(4).prefix(Int(length))
    let gzip = body.dropFirst(4 + Int(length))
    guard let json = (try? JSONSerialization.jsonObject(with: Data(manifest))) as? [String: Any],
          let text = String(data: diagnosticsGunzip(Data(gzip)) ?? Data(), encoding: .utf8) else { return nil }
    return ParsedUpload(manifest: json, sessionText: text)
}

/// 用系统 gunzip 独立解压：gzip 头、CRC-32、长度有一处不对都会失败
private func diagnosticsGunzip(_ data: Data) -> Data? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
    process.arguments = ["-c"]
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = Pipe()
    do {
        try process.run()
    } catch {
        return nil
    }
    input.fileHandleForWriting.write(data)
    try? input.fileHandleForWriting.close()
    let inflated = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return process.terminationStatus == 0 ? inflated : nil
}

@MainActor
func diagnosticsSharingTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let previousMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previousMode) }
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("matchsticks-driver-staion-diagsharing-\(UUID().uuidString)", isDirectory: true)
    try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: root) }

    let endpoint = URL(string: "https://diag.example/v1/sessions")!
    func directory(_ label: String, _ kind: String) -> URL {
        root.appendingPathComponent("\(label)-\(kind)", isDirectory: true)
    }
    /// 单测默认关闭真实系统 NWPathMonitor（monitorsSystemPath: false），网络事件一律经 simulatePathUpdateForTest / simulateNetworkChangeForTest 显式注入。
    func makeModel(_ label: String, transport: any DiagnosticsTransport, sharing: Bool = false, withEndpoint: Bool = true,
                   endpoints: [URL]? = nil, monitorsSystemPath: Bool = false) -> DSModel {
        let model = DSModel(globalStopTap: TestStopTap())
        model.estopSoundPlayer = {}
        model.startSessionRecording(directory: directory(label, "sessions"), outboxDirectory: directory(label, "outbox"),
                                    transport: transport, endpoints: endpoints ?? (withEndpoint ? [endpoint] : []),
                                    monitorsSystemPath: monitorsSystemPath)
        if sharing { model.diagnosticsSharing = true }
        return model
    }
    /// 让记录器与上传器排到主线程的任务都跑完
    func settle(_ seconds: TimeInterval = 0.12) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
    /// 走一遍完整的使能 → 失能 → 收尾
    func runSession(_ model: DSModel) {
        model.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
        model.setEnabled(true)
        model.setEnabled(false)
        model.finishSessionRecordingNow()
        settle()
    }
    func outboxEntries(_ label: String) -> [String] {
        ((try? fileManager.contentsOfDirectory(atPath: directory(label, "outbox").path)) ?? [])
            .filter { $0 != "queue.json" }.sorted()
    }
    let modelLog: (DSModel) -> [String] = { model in model.dsEvents.map(\.text) }
    func requestFileName(_ transport: FakeDiagnosticsTransport, at index: Int = 0) -> String {
        guard transport.requests.indices.contains(index),
              let parsed = parseDiagnosticsUpload(transport.requests[index].body),
              let begin = parsed.manifest["begin"] as? [String: Any],
              let id = begin["id"] as? String else { return "" }
        return "\(id).\(DiagnosticsUpload.outboxFileExtension)"
    }

    // ① 上传地址的解析：只认最新前缀；显式关闭优先于地址；不合法的地址不要
    check(DSModel.diagnosticsEndpoint(environment: ["MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT": "https://x.example/v1/sessions"])
            == URL(string: "https://x.example/v1/sessions"), "环境变量里的地址")
    check(DSModel.diagnosticsEndpoint(environment: ["GHDS_DIAGNOSTICS_ENDPOINT": "https://x.example/v1/sessions"]) == nil,
          "旧前缀别名不生效")
    check(DSModel.diagnosticsEndpoint(environment: ["MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT": "https://x.example/v1/sessions",
                                                    "MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_UPLOAD": "0"]) == nil,
          "DIAGNOSTICS_UPLOAD=0 时地址作废")
    check(DSModel.diagnosticsEndpoint(environment: ["MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT": "ftp://x.example/a"]) == nil,
          "非 http(s) 地址不要")
    check(DSModel.diagnosticsEndpoint(environment: ["MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT": ""]) == nil, "空地址不要")

    // 上传地址队列：空格或逗号分隔，保持顺序；重复的、空的、不合法的条目丢掉（ADR-0013）
    let firstHost = URL(string: "https://pages.example/v1/sessions")!
    let secondHost = URL(string: "https://workers.example/v1/sessions")!
    let key = "MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT"
    check(DSModel.diagnosticsEndpoints(environment: [key: "https://pages.example/v1/sessions https://workers.example/v1/sessions"]) == [firstHost, secondHost],
          "空格分隔的两个地址，保持顺序")
    check(DSModel.diagnosticsEndpoints(environment: [key: "https://pages.example/v1/sessions,https://workers.example/v1/sessions , https://pages.example/v1/sessions"]) == [firstHost, secondHost],
          "逗号分隔、去重、丢掉空的")
    check(DSModel.diagnosticsEndpoints(environment: [key: "https://pages.example/v1/sessions ftp://x.example/a"]) == [firstHost], "不合法的条目丢掉")
    check(DSModel.diagnosticsEndpoints(environment: [key: " , ftp://x.example/a"]) == [], "全不合法 → 空队列，开关不可用")
    check(DSModel.diagnosticsEndpoint(environment: [key: "https://pages.example/v1/sessions https://workers.example/v1/sessions"]) == firstHost,
          "兼容旧调用：取第一个")

    // E2E 共享钩子的三重闸门：AUTO_SIM、钩子为 1、地址来自显式环境变量，缺一不可
    let hook: [String: String] = ["MATCHSTICKS_DRIVER_STAION_E2E_DIAGNOSTICS_SHARING": "1",
                                  "MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT": "http://127.0.0.1:8796/v1/sessions"]
    check(DSModel.e2eSharingHookActive(environment: hook, autoSim: true), "三个条件齐备才生效")
    check(!DSModel.e2eSharingHookActive(environment: hook, autoSim: false), "不是 AUTO_SIM 会话：不生效")
    check(!DSModel.e2eSharingHookActive(environment: ["MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT": "http://127.0.0.1:8796/v1/sessions"], autoSim: true),
          "没设钩子：不生效")
    check(!DSModel.e2eSharingHookActive(environment: ["MATCHSTICKS_DRIVER_STAION_E2E_DIAGNOSTICS_SHARING": "1"], autoSim: true),
          "地址不是来自显式环境变量（比如来自包里的正式地址）：不生效，测试数据到不了正式接收端")
    check(!DSModel.e2eSharingHookActive(environment: ["MATCHSTICKS_DRIVER_STAION_E2E_DIAGNOSTICS_SHARING": "1",
                                                      "MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT": "https://diag.example/v1/sessions",
                                                      "MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_UPLOAD": "0"], autoSim: true),
          "上传被环境变量整体关闭：不生效")

    // ② 默认关闭：记录照常留在本地，但不上传、不进队列
    let off = FakeDiagnosticsTransport()
    let offModel = makeModel("off", transport: off)
    check(offModel.diagnosticsSharing == false, "共享开关默认关闭")
    runSession(offModel)
    check(off.requests.isEmpty && offModel.diagnosticsPendingCount == 0 && outboxEntries("off").isEmpty, "关闭时不上传、不排队")
    check(((try? fileManager.contentsOfDirectory(atPath: directory("off", "sessions").path)) ?? []).contains { $0.hasSuffix(".mssession") },
          "关闭时记录仍然留在本地")

    // ③ 打开后：失能后自动上传一份；请求体用系统 gunzip 独立校验
    let on = FakeDiagnosticsTransport()
    on.scripted = [.success(200)]
    let onModel = makeModel("on", transport: on, sharing: true)
    check(onModel.diagnosticsSharingAvailable, "配置了地址的构建可以共享")
    runSession(onModel)
    settle()
    check(on.requests.count == 1, "恰好发出一次请求（\(on.requests.count)）")
    if let request = on.requests.first {
        check(request.url == endpoint && request.method == "POST" && request.contentType == "application/octet-stream",
              "POST 到配置的地址，二进制请求体")
        if let parsed = parseDiagnosticsUpload(request.body) {
            let begin = parsed.manifest["begin"] as? [String: Any]
            let end = parsed.manifest["end"] as? [String: Any]
            check((parsed.manifest["format"] as? Int) == 1 && (parsed.manifest["id"] as? String) == (begin?["id"] as? String),
                  "清单含 format 与会话 id")
            check((begin?["team"] as? Int) == 0 && (end?["reason"] as? String) == "operatorDisable", "清单带 begin 与 end")
            check(parsed.sessionText.hasPrefix(#"{"type":"begin","format":1,"id":"#)
                    && parsed.sessionText.split(separator: "\n").last?.hasPrefix(#"{"type":"end""#) == true,
                  "解压出来是记录文件原文（首行 begin、末行 end）")
            check(parsed.sessionText.contains(#""type":"disabled""#) && parsed.sessionText.contains(#""reason":"operatorDisable""#),
                  "解压内容含 disabled 行与结束原因")
        } else {
            check(false, "请求体无法按「4 字节清单长度 + 清单 + gzip」解析，或 gzip 校验不过")
        }
    }
    check(onModel.diagnosticsPendingCount == 0 && onModel.diagnosticsUploadedCount == 1, "发完队列为空、累计 1")
    check(outboxEntries("on").isEmpty, "发完 Outbox 里不留请求体")
    let onFileName = requestFileName(on)
    check(!onFileName.isEmpty && modelLog(onModel).contains { $0.hasSuffix(tx("诊断记录已上传：%@", onFileName)) }, "事件日志记下已上传")
    check(!onFileName.isEmpty && modelLog(onModel).contains { $0.hasSuffix(tx("诊断记录已加入上传队列：%@", onFileName)) }, "事件日志记下入队")

    // ④ 使能期间绝不发：在途的取消，没发的等失能后再发
    let gated = FakeDiagnosticsTransport()
    let gatedModel = makeModel("gated", transport: gated, sharing: true)
    runSession(gatedModel)
    check(gated.requests.count == 1 && gated.unanswered.count == 1, "失能后发出第一份，先不应答")
    gatedModel.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
    gatedModel.setEnabled(true)
    check(gated.requests[0].task.cancelled, "重新使能：在途的上传立刻取消")
    gated.answer(.success(200))
    settle()
    check(gatedModel.diagnosticsUploadedCount == 0 && gatedModel.diagnosticsPendingCount == 1, "被取消的请求回来也不算成功")
    gatedModel.setEnabled(false)            // 失能：先把上一份补发出去
    gatedModel.finishSessionRecordingNow()  // 这一份收尾入队，排在后面
    settle()
    check(gated.requests.count == 2 && gatedModel.diagnosticsPendingCount == 2, "失能后补发上一份，新的一份排在后面（共 \(gated.requests.count) 次请求）")
    gated.answer(.success(200))
    settle()
    check(gated.requests.count == 3, "接着发这一份（共 \(gated.requests.count) 次请求）")
    gated.answer(.success(200))
    settle()
    check(gatedModel.diagnosticsUploadedCount == 2 && gatedModel.diagnosticsPendingCount == 0, "两份都发完")

    // ⑤ 服务端 5xx：退避重试，到期才发；注入时钟验证 60 秒
    var now = Date(timeIntervalSince1970: 1_764_000_000)
    let retry = FakeDiagnosticsTransport()
    let retryModel = makeModel("retry", transport: retry, sharing: true)
    retryModel.diagnosticsUploaderForTest?.clock = { now }
    retry.scripted = [.success(503)]
    runSession(retryModel)
    settle()
    check(retryModel.diagnosticsPendingCount == 1 && retryModel.diagnosticsUploadedCount == 0, "503 后留在队列")
    let retryFileName = outboxEntries("retry").first ?? ""
    check(!retryFileName.isEmpty && modelLog(retryModel).contains {
              $0.hasSuffix(tx("诊断记录暂未发出（第 %d 次：%@），稍后重试：%@", 1, "HTTP 503", retryFileName))
          }, "事件日志记下稍后重试")
    retryModel.diagnosticsUploaderForTest?.resume()
    check(retry.requests.count == 1, "退避期内不重发")
    now = now.addingTimeInterval(61)
    retryModel.diagnosticsUploaderForTest?.resume()
    check(retry.requests.count == 2, "60 秒后再发")
    retry.answer(.success(200))
    settle()
    check(retryModel.diagnosticsUploadedCount == 1 && retryModel.diagnosticsPendingCount == 0, "重试成功")

    // ⑥ 连不上：同样退避；网络一变立刻唤醒
    let offline = FakeDiagnosticsTransport()
    let offlineModel = makeModel("offline", transport: offline, sharing: true)
    offline.scripted = [.failure(URLError(.notConnectedToInternet))]
    runSession(offlineModel)
    settle()
    check(offlineModel.diagnosticsPendingCount == 1, "传输失败后留在队列")
    offlineModel.diagnosticsUploaderForTest?.simulateNetworkChangeForTest()
    check(offline.requests.count == 2, "网络变化后立即重发（\(offline.requests.count) 次）")
    offline.answer(.success(200))
    settle()
    check(offlineModel.diagnosticsUploadedCount == 1, "唤醒后重发成功")

    // ⑦ 服务端明确拒绝（4xx）：出队、删文件、不重试
    let rejected = FakeDiagnosticsTransport()
    let rejectedModel = makeModel("rejected", transport: rejected, sharing: true)
    rejected.scripted = [.success(400)]
    runSession(rejectedModel)
    settle()
    check(rejectedModel.diagnosticsPendingCount == 0 && rejectedModel.diagnosticsUploadedCount == 0, "被拒后不重试也不算成功")
    check(outboxEntries("rejected").isEmpty, "被拒的请求体已删除")
    let rejectedFileName = requestFileName(rejected)
    check(!rejectedFileName.isEmpty && modelLog(rejectedModel).contains {
              $0.hasSuffix(tx("接收端拒收了诊断记录（HTTP %d）：%@", 400, rejectedFileName))
          }, "事件日志记下拒收")

    // ⑧ 关掉共享：在途取消、待发删光；设置项跟着落盘，WebUI 改不了这一项
    let disabling = FakeDiagnosticsTransport()
    let disablingModel = makeModel("disabling", transport: disabling, sharing: true)
    runSession(disablingModel)
    check(disabling.unanswered.count == 1, "有一份在途")
    disablingModel.diagnosticsSharing = false
    settle()
    check(disabling.requests[0].task.cancelled && disablingModel.diagnosticsPendingCount == 0, "关掉共享：在途取消、队列清空")
    check(outboxEntries("disabling").isEmpty, "关掉共享：待发的请求体删光")
    check(modelLog(disablingModel).contains { $0.hasSuffix(tx("已关闭共享，删除 %d 份待发送的诊断记录", 1)) }, "事件日志记下已关闭")
    check(DSModel.resolvedSettingsDefaults().bool(forKey: "matchsticks.diagnosticsSharing") == false, "设置项落盘为关闭")
    disablingModel.diagnosticsSharing = true
    check(DSModel.resolvedSettingsDefaults().bool(forKey: "matchsticks.diagnosticsSharing"), "设置项落盘为打开")
    check((try? disablingModel.applyWebSetting(key: "diagnosticsSharing", value: "false")) != nil, "WebUI 不能改共享开关")
    check(disablingModel.diagnosticsSharing, "WebUI 拒绝后开关不变")
    disablingModel.diagnosticsSharing = false
    check(disablingModel.webSettingsSnapshot()["diagnosticsSharing"] == nil, "WebUI 设置快照不暴露共享开关")

    // ⑨ 没配地址的构建：开关不可用，打开也不上传
    let bare = FakeDiagnosticsTransport()
    let bareModel = makeModel("bare", transport: bare, withEndpoint: false)
    check(bareModel.diagnosticsSharingAvailable == false, "没配地址 → 开关不可用")
    bareModel.diagnosticsSharing = true
    runSession(bareModel)
    check(bare.requests.isEmpty && bareModel.diagnosticsPendingCount == 0, "没配地址：打开了也不上传")
    bareModel.diagnosticsSharing = false

    // ⑩ 重启后继续：没发出去的留在 Outbox，新进程起来接着发
    var restartNow = Date() // 用真实当前时间：新进程在测试里改不了时钟之前，会先用真实时钟清一次过期项
    let first = FakeDiagnosticsTransport()
    let firstModel = makeModel("restart", transport: first, sharing: true)
    firstModel.diagnosticsUploaderForTest?.clock = { restartNow }
    first.scripted = [.failure(URLError(.networkConnectionLost))]
    runSession(firstModel)
    settle()
    check(outboxEntries("restart").count == 1 && outboxEntries("restart")[0].hasSuffix(".msdiag"),
          "失败的请求体留在 Outbox（\(outboxEntries("restart"))）")
    // 模拟旧进程退出：停掉旧上传器的在途与重试计时（不清队列），且 makeModel 已关闭其真实 NWPathMonitor，
    // 保证读回期间旧上传器绝不会因迟到回调改写共享 queue.json
    firstModel.diagnosticsUploaderForTest?.pause()
    // 新进程：先恢复设置（开关上次是开着的），再建上传器——与真实启动顺序一致
    let second = FakeDiagnosticsTransport()
    let secondModel = DSModel()
    secondModel.loadPersistedSettings()
    check(secondModel.diagnosticsSharing, "设置从上次的运行恢复：开关仍开着")
    secondModel.startSessionRecording(directory: directory("restart", "sessions"), outboxDirectory: directory("restart", "outbox"),
                                      transport: second, endpoints: [endpoint], monitorsSystemPath: false)
    secondModel.diagnosticsUploaderForTest?.clock = { restartNow }
    check(secondModel.diagnosticsPendingCount == 1, "新进程读回上次没发完的队列")
    check(second.requests.isEmpty, "读回时不立刻重发：上一份还在退避期内")
    settle()
    restartNow = restartNow.addingTimeInterval(120)
    secondModel.diagnosticsUploaderForTest?.resume()
    check(second.requests.count == 1, "新进程把上次那份发了出去")
    second.answer(.success(200))
    settle()
    check(secondModel.diagnosticsUploadedCount == 1 && secondModel.diagnosticsPendingCount == 0, "发完队列为空")
    secondModel.diagnosticsSharing = false

    // ⑪ 多个上传地址轮换（ADR-0013）：失败一次，下一次换第二个地址；再到头绕回第一个
    var rotateNow = Date()
    let rotate = FakeDiagnosticsTransport()
    let rotateModel = makeModel("rotate", transport: rotate, sharing: true, endpoints: [firstHost, secondHost])
    rotateModel.diagnosticsUploaderForTest?.clock = { rotateNow }
    rotate.scripted = [.success(503), .failure(URLError(.timedOut))]
    runSession(rotateModel)
    rotateNow = rotateNow.addingTimeInterval(61)     // 第一次失败后等 60 秒
    rotateModel.diagnosticsUploaderForTest?.resume()
    settle()                                        // 第二次的应答回来、记入失败，才会排第三次
    rotateNow = rotateNow.addingTimeInterval(301)    // 第二次失败后等 5 分钟
    rotateModel.diagnosticsUploaderForTest?.resume()
    let rotateHosts = rotate.requests.map { $0.url.host ?? "?" }
    check(rotate.requests.map(\.url) == [firstHost, secondHost, firstHost],
          "第 1、2、3 次尝试分别用第 1、2、1 个地址（\(rotateHosts)）")
    check(rotate.unanswered.count == 1 && rotateModel.diagnosticsPendingCount == 1, "第三次尝试在途，记录仍在队列")
    rotate.answer(.success(200))
    settle()
    check(rotateModel.diagnosticsUploadedCount == 1 && rotateModel.diagnosticsPendingCount == 0, "绕回第一个地址后成功")

    // ⑫ 网络路径回报与退避保护（#525）：初始回报、相同 .satisfied 重估与 .unsatisfied 都不清 503/429 退避；
    // 只有 .unsatisfied → .satisfied 恢复跃迁或 .satisfied 下实质接口切换才 wake 并补发。全程注入受控路径与假时钟。
    func snapshot(_ satisfied: Bool, _ interfaces: [(String, NWInterface.InterfaceType)] = [("en0", .wifi)]) -> DiagnosticsPathSnapshot {
        DiagnosticsPathSnapshot(isSatisfied: satisfied,
                                interfaces: Set(interfaces.map { DiagnosticsPathSnapshot.Interface(name: $0.0, type: $0.1) }))
    }
    func persistedNextAttempts(_ label: String) -> [Date?] {
        let url = directory(label, "outbox").appendingPathComponent("queue.json")
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(DiagnosticsQueueState.self, from: data) else { return [] }
        return state.items.map(\.nextAttemptAt)
    }

    // ① 启动后的首次初始 .satisfied 回报（含在 503 退避写入后才迟到的初始回报）只记基线、不清退避
    let pathNow = Date(timeIntervalSince1970: 1_764_100_000)
    let initialT = FakeDiagnosticsTransport()
    let initialModel = makeModel("path-initial", transport: initialT, sharing: true)
    initialModel.diagnosticsUploaderForTest?.clock = { pathNow }
    initialT.scripted = [.success(503)]
    runSession(initialModel)
    settle()
    let initialBackoff: [Date?] = [pathNow.addingTimeInterval(60)]
    check(initialT.requests.count == 1 && persistedNextAttempts("path-initial") == initialBackoff,
          "初始回报前置：503 后已写入 60 秒退避并落盘")
    initialModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true))
    settle()
    check(initialT.requests.count == 1, "① 迟到的首次初始 .satisfied 回报不清 503 退避、不重发（\(initialT.requests.count) 次）")
    check(persistedNextAttempts("path-initial") == initialBackoff, "① 初始 .satisfied 回报不改写落盘的退避到期时间")

    // ② 相同 .satisfied 路径的重复重估回调不清 503 / 429 退避
    initialModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true))
    initialModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true))
    settle()
    check(initialT.requests.count == 1 && persistedNextAttempts("path-initial") == initialBackoff,
          "② 相同 .satisfied 路径重复重估不清 503 退避")

    var rateNow = Date(timeIntervalSince1970: 1_764_200_000)
    let rateT = FakeDiagnosticsTransport()
    let rateModel = makeModel("path-429", transport: rateT, sharing: true)
    rateModel.diagnosticsUploaderForTest?.clock = { rateNow }
    rateT.scripted = [.success(429), .success(429)]
    runSession(rateModel)
    rateModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true)) // 基线
    settle()
    check(rateT.requests.count == 1, "② 前置：429 首次初始基线回报也不清退避（\(rateT.requests.count) 次请求）")
    rateNow = rateNow.addingTimeInterval(61)
    rateModel.diagnosticsUploaderForTest?.resume()
    settle()
    let rateBackoff: [Date?] = [rateNow.addingTimeInterval(300)]
    check(rateT.requests.count == 2 && persistedNextAttempts("path-429") == rateBackoff,
          "② 前置：429 第二次失败进入 300 秒指数退避（实际 \(rateT.requests.count) 次请求）")
    for _ in 0..<5 {
        rateModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true))
    }
    settle()
    check(rateT.requests.count == 2, "② 相同 .satisfied 重复重估不清 429 指数退避（\(rateT.requests.count) 次）")
    check(persistedNextAttempts("path-429") == rateBackoff, "② 429 的 300 秒退避到期时间保持不变")

    // ③ .unsatisfied 回调不清退避（含接口列表尚未清空但 status 非 satisfied 的情况）
    rateModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(false))
    rateModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(false, [("en0", .wifi)]))
    rateModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(false))
    settle()
    check(rateT.requests.count == 2, "③ .unsatisfied 回调不清退避、不重发（\(rateT.requests.count) 次）")
    check(persistedNextAttempts("path-429") == rateBackoff, "③ .unsatisfied 回调不改写落盘退避时间")

    // ④ 真实断网恢复跃迁与 .satisfied 下实质接口切换确实 wake 并补发
    let recoveryT = FakeDiagnosticsTransport()
    let recoveryModel = makeModel("path-recovery", transport: recoveryT, sharing: true)
    recoveryModel.diagnosticsUploaderForTest?.clock = { pathNow }
    recoveryT.scripted = [.success(503)]
    runSession(recoveryModel)
    recoveryModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true, [("en0", .wifi)])) // 基线
    recoveryModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(false)) // 断网
    settle()
    check(recoveryT.requests.count == 1 && persistedNextAttempts("path-recovery") == initialBackoff,
          "④ 前置：断网期间不唤醒、退避仍在")
    recoveryModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true, [("en0", .wifi)])) // 恢复为同一接口
    check(recoveryT.requests.count == 2, "④ .unsatisfied → .satisfied 恢复跃迁立即 wake 并补发（\(recoveryT.requests.count) 次）")
    check(recoveryT.unanswered.count == 1, "④ 恢复补发请求确实进入在途")
    recoveryT.answer(.success(200))
    settle()
    check(recoveryModel.diagnosticsUploadedCount == 1 && recoveryModel.diagnosticsPendingCount == 0, "④ 恢复补发后上传成功、队列清空")

    let switchT = FakeDiagnosticsTransport()
    let switchModel = makeModel("path-switch", transport: switchT, sharing: true)
    switchModel.diagnosticsUploaderForTest?.clock = { pathNow }
    switchT.scripted = [.success(503)]
    runSession(switchModel)
    switchModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true, [("en0", .wifi)]))
    switchModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true, [("en4", .wiredEthernet)]))
    check(switchT.requests.count == 2 && switchT.unanswered.count == 1, "④ .satisfied 下 Wi-Fi → 以太网实质切换立即 wake 补发")
    switchT.answer(.success(200))
    settle()
    check(switchModel.diagnosticsUploadedCount == 1 && switchModel.diagnosticsPendingCount == 0, "④ 切网补发后成功、队列清空")

    // ⑤ 第 ⑤ 段场景在可控延迟初始路径回报下稳定通过
    var delayedNow = Date(timeIntervalSince1970: 1_764_300_000)
    let delayedT = FakeDiagnosticsTransport()
    let delayedModel = makeModel("path-delayed-backoff", transport: delayedT, sharing: true)
    delayedModel.diagnosticsUploaderForTest?.clock = { delayedNow }
    delayedT.scripted = [.success(503)]
    runSession(delayedModel)
    delayedModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true)) // 503 之后立即到达的初始回报
    settle()
    delayedModel.diagnosticsUploaderForTest?.resume()
    check(delayedT.requests.count == 1 && delayedT.unanswered.isEmpty,
          "⑤ 受控延迟初始回报后：退避期内不重发（\(delayedT.requests.count) 次）")
    delayedModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true))
    delayedNow = delayedNow.addingTimeInterval(61)
    delayedModel.diagnosticsUploaderForTest?.resume()
    check(delayedT.requests.count == 2, "⑤ 受控延迟初始回报后：60 秒到期仍能重发")
    delayedT.answer(.success(200))
    settle()
    check(delayedModel.diagnosticsUploadedCount == 1 && delayedModel.diagnosticsPendingCount == 0, "⑤ 到期重发成功")

    // ⑤ 第 ⑩ 段场景在可控延迟初始路径回报下稳定通过：旧进程与新进程的迟到初始回报都不改写共享 queue.json
    let restartSuite = TestSettingsSuite.make("org.ghfrc.driverstation.test.diagshare525")
    defer { restartSuite.delete() }
    do {
        var restartClock = Date() // 新进程 startSessionRecording 在注入假时钟前先用真实时钟判到期
        let oldT = FakeDiagnosticsTransport()
        let oldModel = DSModel(settingsDefaults: restartSuite.defaults, persistenceEnabled: true, globalStopTap: TestStopTap())
        oldModel.estopSoundPlayer = {}
        oldModel.startSessionRecording(directory: directory("path-restart", "sessions"),
                                       outboxDirectory: directory("path-restart", "outbox"),
                                       transport: oldT, endpoints: [endpoint], monitorsSystemPath: false)
        oldModel.diagnosticsSharing = true
        oldModel.diagnosticsUploaderForTest?.clock = { restartClock }
        oldT.scripted = [.failure(URLError(.networkConnectionLost))]
        runSession(oldModel)
        settle()
        let restartBackoff: [Date?] = [restartClock.addingTimeInterval(60)]
        check(persistedNextAttempts("path-restart") == restartBackoff, "⑤ 重启前置：旧进程退避已落盘")

        oldModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true)) // 旧上传器迟到的初始回报
        oldModel.diagnosticsUploaderForTest?.pause() // 模拟进程退出：停泵但保留 Outbox
        settle()
        check(persistedNextAttempts("path-restart") == restartBackoff && oldT.requests.count == 1,
              "⑤ 旧上传器迟到初始回报与停止不改写共享 queue.json 退避")

        let newT = FakeDiagnosticsTransport()
        let newModel = DSModel(settingsDefaults: restartSuite.defaults, persistenceEnabled: true, globalStopTap: TestStopTap())
        newModel.estopSoundPlayer = {}
        newModel.loadPersistedSettings()
        check(newModel.diagnosticsSharing, "⑤ 新进程从同一设置域恢复共享开关为开")
        newModel.startSessionRecording(directory: directory("path-restart", "sessions"),
                                       outboxDirectory: directory("path-restart", "outbox"),
                                       transport: newT, endpoints: [endpoint], monitorsSystemPath: false)
        newModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true)) // 注入假时钟前到达的初始回报
        newModel.diagnosticsUploaderForTest?.clock = { restartClock }
        newModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true))
        oldModel.diagnosticsUploaderForTest?.simulatePathUpdateForTest(snapshot(true)) // 新进程读回后旧上传器又收到重估
        settle()
        check(newModel.diagnosticsPendingCount == 1 && newT.requests.isEmpty,
              "⑤ 新进程读回后：受控延迟初始回报下仍在退避期内不重发（\(newT.requests.count) 次）")
        check(persistedNextAttempts("path-restart") == restartBackoff, "⑤ 新进程读回后落盘退避时间仍未被清掉")

        restartClock = restartClock.addingTimeInterval(120)
        newModel.diagnosticsUploaderForTest?.resume()
        check(newT.requests.count == 1, "⑤ 退避到期后新进程正常补发")
        newT.answer(.success(200))
        settle()
        check(newModel.diagnosticsUploadedCount == 1 && newModel.diagnosticsPendingCount == 0, "⑤ 新进程补发成功、队列清空")
        newModel.diagnosticsSharing = false
        oldModel.diagnosticsSharing = false
    }

    // ⑬ #709：后台文件读发路径（bodyFile:）不在 @MainActor 上同步读盘、缺失文件自动出队，且 stop() 取消 NWPathMonitor
    final class AsyncBodyFileTransport: DiagnosticsTransport, @unchecked Sendable {
        final class Token: DiagnosticsCancelable { func cancel() {} }
        private let lock = NSLock()
        private let queue = DispatchQueue(label: "test.diag.bodyfile", qos: .utility)
        private var readOffMainCount = 0
        private var receivedSizes: [Int] = []
        var deleteFileBeforeRead = false

        var stats: (offMain: Int, sizes: [Int]) {
            lock.lock(); defer { lock.unlock() }
            return (readOffMainCount, receivedSizes)
        }

        func send(_ request: URLRequest, body: Data, completion: @escaping (Result<Int, Error>) -> Void) -> any DiagnosticsCancelable {
            completion(.failure(URLError(.cannotLoadFromNetwork)))
            return Token()
        }

        func send(_ request: URLRequest, bodyFile: URL, completion: @escaping (Result<Int, Error>) -> Void) -> (any DiagnosticsCancelable)? {
            let deleteFirst = deleteFileBeforeRead
            queue.async { [weak self] in
                let offMain = !Thread.isMainThread
                if deleteFirst { try? FileManager.default.removeItem(at: bodyFile) }
                guard let data = try? Data(contentsOf: bodyFile) else {
                    completion(.failure(DiagnosticsTransportError.missingBodyFile))
                    return
                }
                if let self {
                    self.lock.lock()
                    if offMain { self.readOffMainCount += 1 }
                    self.receivedSizes.append(data.count)
                    self.lock.unlock()
                }
                completion(.success(200))
            }
            return Token()
        }
    }

    do {
        let asyncT = AsyncBodyFileTransport()
        let asyncModel = makeModel("async-bodyfile", transport: asyncT, sharing: true, monitorsSystemPath: true)
        check(asyncModel.diagnosticsUploaderForTest?.isPathMonitorActiveForTest == true,
              "#709 启用系统路径监听时 NWPathMonitor 处于活跃状态")
        runSession(asyncModel)
        settle(0.2)
        asyncModel.diagnosticsUploaderForTest?.flushIOForTest()
        let st = asyncT.stats
        check(st.offMain == 1 && st.sizes.first.map({ $0 > 0 }) == true
              && asyncModel.diagnosticsUploadedCount == 1 && asyncModel.diagnosticsPendingCount == 0,
              "#709 bodyFile 后台读发路径在非主线程读盘并完成上传（offMain=\(st.offMain)）")

        // 缺失请求体文件经 DiagnosticsTransportError.missingBodyFile 优雅出队而不卡死队列
        asyncT.deleteFileBeforeRead = true
        runSession(asyncModel)
        settle(0.2)
        asyncModel.diagnosticsUploaderForTest?.flushIOForTest()
        check(asyncModel.diagnosticsPendingCount == 0 && asyncModel.diagnosticsUploadedCount == 1,
              "#709 后台路径发现请求体缺失时自动出队不重试")

        // handleAppWillTerminate / stop() 取消 NWPathMonitor
        asyncModel.handleAppWillTerminate()
        check(asyncModel.diagnosticsUploaderForTest?.isPathMonitorActiveForTest == false,
              "#709 退出收尾时 DiagnosticsUploader.stop() 取消并释放 NWPathMonitor")
    }
}
