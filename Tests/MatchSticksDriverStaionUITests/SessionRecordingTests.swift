import AppKit
import DSCore

// MARK: 使能诊断记录的应用层接线（DSModel）：每次使能一份、结束原因取自触发路径、运行环境快照。
//
// 不调用 start()（不启动控制环、不开套接字）：只启动诊断记录，目录指向临时位置；
// 链路与客户端事件由测试直接投递，走与 client.eventHandler 相同的处理路径。

@MainActor
func sessionRecordingTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("matchsticks-driver-staion-sessionrecording-\(UUID().uuidString)", isDirectory: true)
    try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: root) }

    func directory(_ label: String) -> URL { root.appendingPathComponent(label, isDirectory: true) }
    func makeModel(_ label: String) -> DSModel {
        let model = DSModel(globalStopTap: TestStopTap())
        model.estopSoundPlayer = {}
        model.startSessionRecording(directory: directory(label))
        return model
    }
    func files(_ label: String) -> [URL] {
        ((try? fileManager.contentsOfDirectory(at: directory(label), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == SessionLogFormat.fileExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    func lines(_ label: String) -> [[String: Any]] {
        guard let url = files(label).first else { return [] }
        return SessionLogReader.lines(in: (try? Data(contentsOf: url)) ?? Data())
    }
    func int(_ line: [String: Any], _ key: String) -> Int? { (line[key] as? NSNumber)?.intValue }
    func text(_ line: [String: Any], _ key: String) -> String? { line[key] as? String }
    func types(_ rows: [[String: Any]]) -> [String] { rows.compactMap { $0["type"] as? String } }
    func summary(_ rows: [[String: Any]]) -> [String: Any] { (rows.last?["summary"] as? [String: Any]) ?? [:] }

    // ① 操作员使能 → 失能：一份文件，原因 operatorDisable；事件日志、链路状态都在时间线里
    let model = makeModel("operator")
    check(files("operator").isEmpty, "只启动诊断记录不建文件")
    model.teamNumber = 254
    model.manualIP = "127.0.0.1"
    model.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
    model.handleClientEventForTest(.log("link established with 127.0.0.1"))
    model.pumpSessionRecording()
    check(files("operator").isEmpty, "未使能不建文件")
    model.setEnabled(true)
    check(model.enabled, "已连接时使能成功")
    model.pumpSessionRecording()
    check(files("operator").count == 1, "按下使能即建一份文件（\(files("operator").count)）")
    model.handleClientEventForTest(.log("tcp channel open (127.0.0.1:1740)"))
    model.setEnabled(false)
    check(model.enabled == false, "失能")
    model.finishSessionRecordingNow()
    let operatorRows = lines("operator")
    let operatorKinds = types(operatorRows)
    check(operatorKinds == ["begin", "event", "event", "event", "disabled", "event", "end"],
          "行序：预卷事件 → 使能事件 → 客户端事件 → disabled → 失能事件 → end（\(operatorKinds)）")
    check(text(operatorRows.last ?? [:], "reason") == "operatorDisable", "结束原因 = 操作员失能")
    let begin = operatorRows.first ?? [:]
    check(int(begin, "team") == 254 && text(begin, "manualIP") == "127.0.0.1", "begin 带队伍号与机器人地址")
    check((begin["simulator"] as? NSNumber)?.boolValue == true && text(begin, "connectedHost") == "127.0.0.1",
          "回环地址标明是模拟器")
    check(int(begin, "connectedBeforeMs") ?? -1 >= 0, "begin 记下使能前已连接")
    let operatorSummary = summary(operatorRows)
    check(int(operatorSummary, "enabledMs") ?? -1 >= 0 && int(operatorSummary, "uncleanExit") == 0,
          "summary：使能时长已知、非异常退出")
    let preRollEvent = operatorRows.first { text($0, "text")?.hasPrefix("link established") == true } ?? [:]
    check((preRollEvent["t"] as? NSNumber)?.doubleValue ?? 0 <= 0, "连上机器人之后的事件以负 t 进预卷")

    // ② 急停：原因 estop，summary.estop，带 estop 标记
    let estop = makeModel("estop")
    estop.handleClientEventForTest(.commState(.connected(host: "10.2.54.2")))
    estop.setEnabled(true)
    estop.triggerEstop()
    estop.finishSessionRecordingNow()
    let estopRows = lines("estop")
    check(text(estopRows.last ?? [:], "reason") == "estop", "急停：结束原因 = estop（\(text(estopRows.last ?? [:], "reason") ?? "nil")）")
    check((summary(estopRows)["estop"] as? NSNumber)?.boolValue == true, "急停：summary.estop")
    check(estopRows.contains { text($0, "type") == "mark" && text($0, "kind") == "estop" }, "急停：带 estop 标记")
    check((estopRows.first?["simulator"] as? NSNumber)?.boolValue == false, "非回环地址标明是真机器人")

    // ③ UI 看门狗：原因 watchdog，带冻结时长
    let watchdog = makeModel("watchdog")
    watchdog.handleClientEventForTest(.commState(.connected(host: "10.2.54.2")))
    watchdog.setEnabled(true)
    watchdog.handleClientEventForTest(.watchdogTripped(frozenSeconds: 0.21))
    check(watchdog.enabled == false, "看门狗触发后失能")
    watchdog.finishSessionRecordingNow()
    let watchdogRows = lines("watchdog")
    let watchdogSummary = summary(watchdogRows)
    check(text(watchdogRows.last ?? [:], "reason") == "watchdog", "看门狗：结束原因 = watchdog")
    check(int(watchdogSummary, "uiStalls") == 1 && int(watchdogSummary, "maxUiStallMs") == 210,
          "看门狗：UI 卡顿 1 次、210ms（\(String(describing: watchdogSummary["uiStalls"]))）")

    // ④ 通信失联：原因 autoDisable，带原因细节与链路落下标记
    let auto = makeModel("auto")
    auto.handleClientEventForTest(.commState(.connected(host: "10.2.54.2")))
    auto.setEnabled(true)
    auto.handleClientEventForTest(.commState(.searching))
    auto.handleClientEventForTest(.autoDisabled(reason: "communication lost (> 1250ms silence)"))
    check(auto.enabled == false, "自动失能后失能")
    auto.finishSessionRecordingNow()
    let autoRows = lines("auto")
    check(text(autoRows.last ?? [:], "reason") == "autoDisable", "失联：结束原因 = autoDisable")
    let autoDisabled = autoRows.first { text($0, "type") == "disabled" } ?? [:]
    check(text(autoDisabled, "detail") == "communication lost (> 1250ms silence)", "失联：disabled 行带原因细节")
    check(autoRows.contains { text($0, "type") == "mark" && text($0, "kind") == "linkDown" },
          "失联：时间线里有链路落下标记")

    // ⑤ 使能中应用退出：按 appQuit 收尾
    let quit = makeModel("quit")
    quit.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
    quit.setEnabled(true)
    let captureURL = directory("quit-capture").appendingPathComponent("quit.dsrec")
    let quitBox = Mirror(reflecting: quit).descendant("recorderBox") as? RecorderBox
    check(quitBox != nil, "使能中退出：取得现有抓包录制盒")
    var enabledControl = ControlWord()
    enabledControl.enabled = true
    enabledControl.mode = .teleoperated
    quitBox?.start(directory: captureURL.deletingLastPathComponent()) { $0.appendingPathComponent(captureURL.lastPathComponent) }
    quitBox?.record(.controlOut, NICodec.controlPacket(seq: 1, control: enabledControl, request: RequestWord(),
                                                       alliance: .red1, joysticks: []))
    var quitSentDisable = false
    quit.synchronousDisableSenderForTest = {
        quitSentDisable = true
        for seq in UInt16(2)...4 {
            quitBox?.record(.controlOut, NICodec.controlPacket(seq: seq, control: ControlWord(), request: RequestWord(),
                                                               alliance: .red1, joysticks: []))
        }
    }
    quit.handleAppWillTerminate()
    check(quitSentDisable && !quit.enabled, "使能中退出：先同步发送失能再收尾")
    check(quitBox?.currentFileName == nil, "使能中退出：同步失能补帧后关闭抓包录制器")
    quit.handleAppWillTerminate()
    let quitReplay = try? ReplaySource(fileURL: captureURL)
    let quitControls = quitReplay?.records.filter { $0.direction == .controlOut }.compactMap { NICodec.decodeControl($0.payload) } ?? []
    check(quitControls.count == 4 && quitControls.first?.control.enabled == true
          && quitControls.suffix(3).count == 3 && quitControls.suffix(3).allSatisfy { !$0.control.enabled },
          "使能中退出：抓包完整回放且末尾恰好保留三帧同步失能")
    check(text(lines("quit").last ?? [:], "reason") == "appQuit", "使能中退出：结束原因 = appQuit")

    // ⑤b #598 回归：刚手动失能后立即正常退出（尚未经过 3 个 20ms 控制周期），handleAppWillTerminate 仍须同步补发 3 帧失能，
    // 且保持原 operatorDisable 会话记录不造假、重复调用 handleAppWillTerminate 仍幂等。
    let earlyDisableQuit = makeModel("early-disable-quit")
    earlyDisableQuit.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
    earlyDisableQuit.setEnabled(true)
    let earlyCaptureURL = directory("early-disable-quit-capture").appendingPathComponent("early-quit.dsrec")
    let earlyBox = Mirror(reflecting: earlyDisableQuit).descendant("recorderBox") as? RecorderBox
    check(earlyBox != nil, "提前失能后退出：取得现有抓包录制盒")
    earlyBox?.start(directory: earlyCaptureURL.deletingLastPathComponent()) { $0.appendingPathComponent(earlyCaptureURL.lastPathComponent) }
    earlyBox?.record(.controlOut, NICodec.controlPacket(seq: 1, control: enabledControl, request: RequestWord(),
                                                        alliance: .red1, joysticks: []))
    earlyDisableQuit.setEnabled(false)
    var earlyDisableFlushes = 0
    earlyDisableQuit.synchronousDisableSenderForTest = {
        earlyDisableFlushes += 1
        for seq in UInt16(2)...4 {
            earlyBox?.record(.controlOut, NICodec.controlPacket(seq: seq, control: ControlWord(), request: RequestWord(),
                                                                alliance: .red1, joysticks: []))
        }
    }
    earlyDisableQuit.handleAppWillTerminate()
    earlyDisableQuit.handleAppWillTerminate()
    check(earlyDisableFlushes == 1, "提前失能后退出：handleAppWillTerminate 恰好补发一次同步 3 帧失能且幂等（#598，实际 \(earlyDisableFlushes)）")
    check(earlyBox?.currentFileName == nil, "提前失能后退出：同步补帧后关闭抓包录制器")
    let earlyReplay = try? ReplaySource(fileURL: earlyCaptureURL)
    let earlyControls = earlyReplay?.records.filter { $0.direction == .controlOut }.compactMap { NICodec.decodeControl($0.payload) } ?? []
    check(earlyControls.count == 4 && earlyControls.first?.control.enabled == true
          && earlyControls.suffix(3).count == 3 && earlyControls.suffix(3).allSatisfy { !$0.control.enabled && !$0.control.estop },
          "提前失能后退出：抓包末尾仍保证连续 3 帧非急停失能（#598）")
    check(files("early-disable-quit").count == 1
          && text(lines("early-disable-quit").last ?? [:], "reason") == "operatorDisable",
          "提前失能后退出：保留原 operatorDisable 会话，不伪造第二份会话（#598）")

    // ⑥ 安全门拒绝的使能不建文件
    let denied = makeModel("denied")
    denied.commState = .searching
    denied.setEnabled(true)
    denied.pumpSessionRecording()
    check(denied.enabled == false && files("denied").isEmpty, "未连接时使能被拒，不建文件")

    // ⑦ 运行环境快照
    let snapshot = makeModel("snapshot")
    snapshot.teamNumber = 8
    snapshot.commState = .connected(host: "172.22.11.2")
    let manifest = snapshot.sessionManifest(practice: true)
    check(manifest.teamNumber == 8 && manifest.simulator == false && manifest.practice == true, "快照：队伍号、真机器人、练习赛")
    check(manifest.candidates == ["10.0.8.2", "172.22.11.2"] && manifest.connectedHost == "172.22.11.2",
          "快照：发送候选与当前主机（\(manifest.candidates)）")
    check(manifest.mode == "teleoperated" && manifest.alliance == "red1" && manifest.protocolKind == "ni",
          "快照：模式、站位、协议")
    check(manifest.controlPeriodMS == 20 && manifest.silenceLimitMS == 1250 && manifest.heartbeatLimitMS == 200,
          "快照：控制环节拍与两个阈值")
    check(manifest.cpuCores > 0 && manifest.memoryGB > 0 && ["arm64", "x86_64"].contains(manifest.architecture),
          "快照：本机硬件概况")
    check(manifest.osVersion.isEmpty == false, "快照：带操作系统版本")
    check(manifest.appVersion.contains("/") == false && manifest.build.contains("/") == false,
          "快照：版本号与构建号里不夹带路径")
    snapshot.commState = .connected(host: "127.0.0.1")
    check(snapshot.sessionManifest(practice: false).simulator == true, "快照：回环主机判为模拟器")

    // ⑧ 环境开关：只认最新前缀
    check(SessionLogFormat.disabledByEnvironment(environment: [:]) == false, "默认开启诊断记录")
    check(SessionLogFormat.disabledByEnvironment(environment: ["MATCHSTICKS_DRIVER_STAION_SESSION_LOG": "0"]),
          "MATCHSTICKS_DRIVER_STAION_SESSION_LOG=0 关闭诊断记录")
    check(SessionLogFormat.disabledByEnvironment(environment: ["GHDS_SESSION_LOG": "0"]) == false,
          "旧前缀别名不会关掉新功能")

    // ⑨ 再次启动：上次没写完的记录被补上「异常退出」
    let relaunchDirectory = directory("relaunch")
    try? fileManager.createDirectory(at: relaunchDirectory, withIntermediateDirectories: true)
    let unfinished = relaunchDirectory.appendingPathComponent("session-old.\(SessionLogFormat.fileExtension)")
    try? "{\"type\":\"begin\",\"format\":1}\n".write(to: unfinished, atomically: true, encoding: .utf8)
    try? fileManager.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: unfinished.path)
    let relaunch = makeModel("relaunch")
    relaunch.pumpSessionRecording() // 补标记在记录队列上执行，等它落盘
    let relaunchRows = SessionLogReader.lines(in: (try? Data(contentsOf: unfinished)) ?? Data())
    check(text(relaunchRows.last ?? [:], "reason") == "uncleanExit", "再次启动：补上「异常退出」标记")

    let telemetry = makeModel("telemetry")
    let realBytes = Data([
        0x00, 0x29, 0x01, 0x00, 0x31, 0x0C, 0x8D, 0x01,
        0x22, 0x05, 0x02,
        0x41, 0x86, 0x43, 0x8F, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x40, 0x98, 0xCE, 0x75,
        0x41, 0x81, 0x3B, 0xBE, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x40, 0x65, 0xA0, 0x9E,
    ])
    var realCAN = ByteWriter()
    realCAN.f32be(0.25)
    realCAN.u32be(0); realCAN.u32be(0); realCAN.u8(0); realCAN.u8(0)
    var realWriter = ByteWriter()
    realWriter.bytes(realBytes)
    NICodec.appendTag(0x0E, realCAN.data, to: &realWriter)
    let realResponse = NICodec.decodeResponse(realWriter.data)
    let expectedCores = [
        [Float(bitPattern: 0x4186438F), 0, 0, Float(bitPattern: 0x4098CE75)],
        [Float(bitPattern: 0x41813BBE), 0, 0, Float(bitPattern: 0x4065A09E)],
    ]
    telemetry.handleClientEventForTest(.response(realResponse!))
    check(telemetry.cpuCores == expectedCores, "真实 CPU 应答经 DSModel 发布后保留两核逐位数据")
    check(abs(telemetry.batteryVolts - 12.55078125) < 0.000001, "真实应答同时发布电池字段")
    check(abs(telemetry.can.utilizationPercent - 0.25) < 0.000001, "真实 CAN 标签同时发布")

    Thread.sleep(forTimeInterval: 0.11)
    let nextWithoutTelemetryTags = NICodec.decodeResponse(Data([
        0x00, 0x2A, 0x01, 0x00, 0x31, 0x0C, 0x70, 0x00,
    ]))
    telemetry.handleClientEventForTest(.response(nextWithoutTelemetryTags!))
    check(telemetry.cpuCores == expectedCores, "后续无 0x05 标签的应答不清空上一次 CPU 数据")
    check(abs(telemetry.can.utilizationPercent - 0.25) < 0.000001, "后续无 0x0E 标签的应答不把 CAN 重置为 0")

    let coalesced = makeModel("coalesced")
    coalesced.handleClientEventForTest(.response(nextWithoutTelemetryTags!))
    coalesced.handleClientEventForTest(.response(realResponse!))
    coalesced.handleClientEventForTest(.response(nextWithoutTelemetryTags!))
    Thread.sleep(forTimeInterval: 0.11)
    coalesced.handleClientEventForTest(.response(nextWithoutTelemetryTags!))
    check(coalesced.cpuCores == expectedCores, "100ms 节流窗内，后续无标签包不覆盖待发布 CPU 数据")
    check(abs(coalesced.can.utilizationPercent - 0.25) < 0.000001, "100ms 节流窗内不覆盖待发布 CAN 数据")

    // 每个场景恰好一份文件
    for label in ["operator", "estop", "watchdog", "auto", "quit", "relaunch"] {
        check(files(label).count == 1, "\(label)：恰好一份记录（\(files(label).count)）")
    }
    check(files("snapshot").isEmpty, "只取快照不建文件")

    sessionEndReasonOrderingTests(check, root: root)
    realLoopbackQuitSafetyChainTests(check, root: root)
}

// MARK: #450 结束原因归类顺序：区分「真实看门狗/自动失能」与「MainActor 调度交错造成的误归类」

@MainActor
private func sessionEndReasonOrderingTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
                                           root: URL) {
    let fileManager = FileManager.default
    func makeOrderingModel(_ label: String) -> DSModel {
        let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
        model.hidPoller = { [] }
        model.soundsEnabled = false
        model.enableDisableSoundsEnabled = false
        model.estopSoundPlayer = {}
        model.practiceAudio.playHandler = { _ in }
        model.manualIP = "127.0.0.1"
        model.startSessionRecording(directory: root.appendingPathComponent(label, isDirectory: true))
        model.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
        model.setEnabled(true)
        model.pumpSessionRecording()
        return model
    }
    func rows(_ label: String) -> [[String: Any]] {
        let dir = root.appendingPathComponent(label, isDirectory: true)
        let files = ((try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == SessionLogFormat.fileExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard let url = files.first else { return [] }
        return SessionLogReader.lines(in: (try? Data(contentsOf: url)) ?? Data())
    }
    func text(_ line: [String: Any], _ key: String) -> String? { line[key] as? String }

    // A. 控制环已触发看门狗（aiHost 同步停了输出），MainActor 20ms 轮询 / onStateChange 抢在 handle(.watchdogTripped) 前跑：
    //    不得提前用 .autoDisable 猜原因收尾；应由随后到达的 handle 落真实原因 watchdog。
    do {
        let label = "order-watchdog"
        let model = makeOrderingModel(label)
        check(model.enabled, "A 前置：手动会话已使能")
        model.deliverLoopEventToHostOnlyForTest(.watchdogTripped(frozenSeconds: 0.32))
        check(model.latestPublishedSnapshotEnabled == false, "A 安全前提：控制环/aiHost 侧输出已同步关闭")
        model.pollAndPublishSnapshot()
        model.syncStateFromAIHost()
        model.deliverMainActorEventFromLoopForTest(.watchdogTripped(frozenSeconds: 0.32))
        model.finishSessionRecordingNow()
        let end = rows(label).last ?? [:]
        check(text(end, "reason") == "watchdog",
              "A 看门狗事件不得被提前轮询误归类为其他原因（实得 \(text(end, "reason") ?? "nil")）")
        check(text(end, "detail") == "UI 冻结 >200ms",
              "A 看门狗结束 detail 保留真实原因（实得 \(text(end, "detail") ?? "nil")）")
        check(model.enabled == false, "A 最终主线程使能状态已同步为失能")
    }

    // B. 控制环失联自动失能：.commState(.searching) + .autoDisabled(reason) 同步进 aiHost，MainActor 交错轮询后按序 handle：
    //    结束原因 autoDisable 且 detail 必须是真实 reason，不能是兜底 "AI"。
    do {
        let label = "order-autodisable"
        let reason = "communication lost (> 1250ms silence)"
        let model = makeOrderingModel(label)
        model.deliverLoopEventToHostOnlyForTest(.commState(.searching))
        model.deliverLoopEventToHostOnlyForTest(.autoDisabled(reason: reason))
        check(model.latestPublishedSnapshotEnabled == false, "B 安全前提：失联后输出已同步关闭")
        model.pollAndPublishSnapshot()
        model.syncStateFromAIHost()
        model.deliverMainActorEventFromLoopForTest(.commState(.searching))
        model.deliverMainActorEventFromLoopForTest(.autoDisabled(reason: reason))
        model.finishSessionRecordingNow()
        let end = rows(label).last ?? [:]
        check(text(end, "reason") == "autoDisable" && text(end, "detail") == reason,
              "B 真实失联自动失能保留原 reason 详情（实得 \(text(end, "reason") ?? "nil") / \(text(end, "detail") ?? "nil")）")
    }

    // C. 跨调度器边界：探针/操作员 GCD 定时器 block 在已触发的循环安全事件 Task 之前执行：
    //    若控制环在探针失能之前已发生自动失能/看门狗，会话真实原因不能被写成 operatorDisable 掩盖安全事件。
    do {
        let label = "probe-after-auto"
        let reason = "communication lost (> 1250ms silence)"
        let model = makeOrderingModel(label)
        model.deliverLoopEventToHostOnlyForTest(.autoDisabled(reason: reason))
        model.setEnabled(false) // 干测试非 AUTO_SIM，直接执行探针定时器内部调用的 setEnabled(false)
        model.deliverMainActorEventFromLoopForTest(.autoDisabled(reason: reason))
        model.finishSessionRecordingNow()
        let end = rows(label).last ?? [:]
        check(text(end, "reason") == "autoDisable" && text(end, "detail") == reason,
              "C1 循环侧先发生的自动失能不被后到的探针定时器掩盖成 operatorDisable（实得 \(text(end, "reason") ?? "nil")）")
    }

    do {
        let label = "probe-after-watchdog"
        let model = makeOrderingModel(label)
        model.deliverLoopEventToHostOnlyForTest(.watchdogTripped(frozenSeconds: 0.25))
        model.setEnabled(false) // 干测试非 AUTO_SIM，直接执行探针定时器内部调用的 setEnabled(false)
        model.deliverMainActorEventFromLoopForTest(.watchdogTripped(frozenSeconds: 0.25))
        model.finishSessionRecordingNow()
        let end = rows(label).last ?? [:]
        check(text(end, "reason") == "watchdog",
              "C2 循环侧先发生的看门狗不被后到的探针定时器掩盖成 operatorDisable（实得 \(text(end, "reason") ?? "nil")）")
    }

    do {
        // 对照：没有更早的循环安全事件时，探针到点失能仍然如实记为 operatorDisable
        let label = "probe-clean-disable"
        let model = makeOrderingModel(label)
        model.setEnabled(false) // 干测试非 AUTO_SIM，直接执行探针定时器内部调用的 setEnabled(false)
        model.finishSessionRecordingNow()
        let end = rows(label).last ?? [:]
        check(text(end, "reason") == "operatorDisable", "C3 正常探针到点失能仍记 operatorDisable（实得 \(text(end, "reason") ?? "nil")）")
    }

    // D. 空闲期（已失能时）到达的迟到自动失能事件不得残留 sessionEndContext 污染下一轮使能
    do {
        let model = makeOrderingModel("stale-context")
        model.setEnabled(false)
        model.handleClientEventForTest(.autoDisabled(reason: "communication lost (> 1250ms silence)"))
        check(model.enabled == false, "D 空闲期迟到事件不改变当前未使能状态")
        model.setEnabled(true)
        check(model.enabled && model.sessionEndContextReasonForTest == nil,
              "D 新一轮使能开始时不得继承空闲期残留的结束原因（实得 \(String(describing: model.sessionEndContextReasonForTest))）")
        model.setEnabled(false)
        model.finishSessionRecordingNow()
    }
}

// MARK: #578 / #598 真实回环 UDP 控制环退出安全链（零固定端口冲突：临时 UDP 端口 + 真实 DSClient + 真实 .dsrec）

@MainActor
private func realLoopbackQuitSafetyChainTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
                                              root: URL) {
    let fileManager = FileManager.default
    func pumpUntil(_ timeout: TimeInterval, _ predicate: @MainActor () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }
    func decodeControls(at url: URL) -> [NICodec.ControlPacket] {
        guard let replay = try? ReplaySource(fileURL: url) else { return [] }
        return replay.records.filter { $0.direction == .controlOut }.compactMap { NICodec.decodeControl($0.payload) }
    }
    func trailingDisabledCount(_ controls: [NICodec.ControlPacket], allowEstop: Bool) -> Int {
        var count = 0
        for pkt in controls.reversed() {
            if pkt.control.enabled || (!allowEstop && pkt.control.estop) { break }
            count += 1
        }
        return count
    }
    func latestSessionReason(in dir: URL) -> String? {
        let files = ((try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == SessionLogFormat.fileExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard let last = files.last else { return nil }
        let rows = SessionLogReader.lines(in: (try? Data(contentsOf: last)) ?? Data())
        return rows.last?["reason"] as? String
    }

    enum QuitMode { case enabledQuit, immediateEarlyDisableQuit, estopThenQuit }
    let cases: [(String, QuitMode)] = [
        ("loopback-enabled-quit", .enabledQuit),
        ("loopback-early-disable-quit", .immediateEarlyDisableQuit),
        ("loopback-estop-then-quit", .estopThenQuit),
    ]

    for (label, mode) in cases {
        let robot = AISimRobot()
        do {
            try robot.start()
        } catch {
            check(false, "\(label): 启动临时端口回环模拟器失败（\(error)）")
            continue
        }
        defer { robot.stop() }
        guard let endpoint = robot.endpoint else {
            check(false, "\(label): 临时端口回环模拟器无端点")
            continue
        }

        let dir = root.appendingPathComponent(label, isDirectory: true)
        let sessionsDir = dir.appendingPathComponent("sessions", isDirectory: true)
        let capturesDir = dir.appendingPathComponent("captures", isDirectory: true)
        try? fileManager.createDirectory(at: capturesDir, withIntermediateDirectories: true)

        let client = DSClient()
        client.updateConfig { cfg in
            cfg.controlPort = endpoint.controlPort
            cfg.responsePort = 0
            cfg.tcpPort = 0
        }
        let tap = TestStopTap()
        let model = DSModel(persistenceEnabled: false, globalStopTap: tap, client: client)
        model.hidPoller = { [] }
        model.soundsEnabled = false
        model.enableDisableSoundsEnabled = false
        model.estopSoundPlayer = {}
        model.practiceAudio.playHandler = { _ in }
        model.practiceAudio.finishHandler = {}
        model.shortcuts.refresh()
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        model.startSessionRecording(directory: sessionsDir,
                                    outboxDirectory: dir.appendingPathComponent("outbox", isDirectory: true),
                                    endpoints: [], monitorsSystemPath: false)

        let captureURL = capturesDir.appendingPathComponent("\(label).dsrec")
        let box = Mirror(reflecting: model).descendant("recorderBox") as? RecorderBox
        box?.start(directory: capturesDir) { _ in captureURL }
        client.recordSink = { [box] dir, data in box?.record(dir, data) }

        let hbQueue = DispatchQueue(label: "test.loopback.quit.hb.\(label)")
        let hbTimer = DispatchSource.makeTimerSource(queue: hbQueue)
        hbTimer.schedule(deadline: .now(), repeating: .milliseconds(10))
        hbTimer.setEventHandler { model.beatHeartbeatForAITest() }
        hbTimer.resume()
        defer {
            hbTimer.cancel()
            client.stop()
        }

        model.startClientForAITest()
        let connected = pumpUntil(3.0) { model.commConnected }
        check(connected, "\(label): 真实回环 UDP 建链成功")
        guard connected else { continue }

        model.setEnabled(true)
        model.pollAndPublishSnapshot()
        let sawEnabledOnWire = pumpUntil(2.0) {
            model.enabled && model.robotStatus.enabled
        }
        check(sawEnabledOnWire, "\(label): 模拟器已实际回显 enabled=true")

        switch mode {
        case .enabledQuit:
            model.handleAppWillTerminate()
        case .immediateEarlyDisableQuit:
            // 0ms 间隔：手动失能后立刻退出，验证 #598 在无 20ms 定时补发时仍同步送出 ≥3 帧失能
            model.setEnabled(false)
            model.handleAppWillTerminate()
        case .estopThenQuit:
            model.triggerEstop(source: .globalShortcut)
            model.handleAppWillTerminate()
        }

        check(client.localUDPPortForTest == nil, "\(label): handleAppWillTerminate 退出后 UDP 端口已显式关闭释放")
        check(box?.currentFileName == nil, "\(label): handleAppWillTerminate 后抓包器已关闭")
        let controls = decodeControls(at: captureURL)
        check(controls.contains { $0.control.enabled }, "\(label): 真实 .dsrec 抓包含有使能控制包（共 \(controls.count) 包）")

        switch mode {
        case .enabledQuit:
            let trailing = trailingDisabledCount(controls, allowEstop: false)
            check(trailing >= 3 && !controls.contains { $0.control.estop },
                  "\(label): 使能态正常退出真实 .dsrec 末尾连续 ≥3 帧非急停失能（实得 \(trailing) 帧，急停包 0）")
            check(latestSessionReason(in: sessionsDir) == "appQuit",
                  "\(label): 使能态正常退出会话 reason=appQuit（实得 \(latestSessionReason(in: sessionsDir) ?? "nil")）")
        case .immediateEarlyDisableQuit:
            let trailing = trailingDisabledCount(controls, allowEstop: false)
            check(trailing >= 3 && !controls.contains { $0.control.estop },
                  "\(label): 刚手动失能后立即退出真实 .dsrec 末尾仍连续 ≥3 帧非急停失能（#598，实得 \(trailing) 帧）")
            check(latestSessionReason(in: sessionsDir) == "operatorDisable",
                  "\(label): 提前失能后退出保留原 operatorDisable 会话（实得 \(latestSessionReason(in: sessionsDir) ?? "nil")）")
        case .estopThenQuit:
            let trailingAny = trailingDisabledCount(controls, allowEstop: true)
            let trailingEstop = controls.suffix(3).allSatisfy { !$0.control.enabled && $0.control.estop }
            check(trailingAny >= 3 && trailingEstop,
                  "\(label): 急停后退出真实 .dsrec 末尾连续 ≥3 帧保持 estop=1 且 enabled=0（实得 \(trailingAny) 帧）")
            check(latestSessionReason(in: sessionsDir) == "estop",
                  "\(label): 急停后退出会话保持 reason=estop，不冒充 appQuit（实得 \(latestSessionReason(in: sessionsDir) ?? "nil")）")
        }
    }
}
