// DSCoreRoomBench — 一个 Driver Station 实例（独立进程）。
//
// 这里跑的就是 Tauri 壳后面那套生产代码：CoreBridge + MatchRoomBridge + DSClient。壳层做的事由本进程代劳：
//   • 泵线程每 20ms 轮询一次状态（对应壳层的 ds_core_poll_json）；
//   • 一条独立线程每 20ms 打一次心跳（对应前端 UI 线程的 __MDS_UI_BEAT__ → ds_core_heartbeat），可暂停用来触发看门狗；
//   • 房间命令一律走 CoreBridge.roomCall（与 C ABI ds_core_room_call 同一个入口，同一套 JSON 参数校验）。
// 唯一直接注入的是 DSClient 的三个机器人链路端口与房间的回环绑定：C ABI 的 ds_core_configure 不带端口，
// 不注入的话多个实例会抢同一个 UDP 1150（docs/bench-checklist.md 2P-0）。
//
// 证据逐实例落在自己的目录里：控制包与应答包（发送系统调用之后立刻取时钟）、状态样本、房间事件、桥接层日志、
// 收到的每条命令。全部时间戳取同一个系统单调时钟。
import Foundation
import DSCore
import DSCoreFFI

func benchInstanceMain(_ arguments: [String]) -> Never {
    var configPath: String?
    var iterator = arguments.makeIterator()
    while let flag = iterator.next() {
        if flag == "--config" { configPath = iterator.next() }
    }
    guard let configPath,
          let text = try? String(contentsOfFile: configPath, encoding: .utf8),
          let config = benchParse(text) else {
        FileHandle.standardError.write(Data("instance: 需要 --config <实例配置 JSON>\n".utf8))
        exit(2)
    }
    do {
        try BenchInstance(config: config).run()
    } catch {
        FileHandle.standardError.write(Data("instance: \(error)\n".utf8))
        exit(3)
    }
}

final class BenchInstance: @unchecked Sendable {
    private let config: [String: Any]
    private let identifier: String
    private let directory: String
    private let client: DSClient
    private let bridge: CoreBridge
    private let packets: JSONLWriter
    private let samples: JSONLWriter
    private let fullSamples: JSONLWriter
    private let roomEvents: JSONLWriter
    private let bridgeLog: TextWriter
    private let commandLog: JSONLWriter
    private let markers: JSONLWriter
    private let tickLog: JSONLWriter
    private let packetQueue = DispatchQueue(label: "DSCoreRoomBench.packets", qos: .userInitiated)
    private let stateLock = NSLock()
    private var running = true
    private var beatPaused = false
    private var seenLogSeq: UInt64 = 0
    private var seenRoomEventSeq: UInt64 = 0
    private var lastKey = ""
    private var lastTickKind = ""
    /// 负对照时往控制包记录里做手脚的方式（missing-timestamp / undecodable / stop-recording）；平时是 nil。受 stateLock 保护。
    private var evidenceFault: String?

    private struct Invalid: Error, CustomStringConvertible {
        let description: String
    }

    init(config: [String: Any]) throws {
        let identifier = config["id"] as? String ?? "instance"
        let directory = config["dir"] as? String ?? "."
        let robot = config["robot"] as? [String: Any] ?? [:]
        guard let controlPort = UInt16(exactly: benchNumber(robot, "control") ?? -1),
              let responsePort = UInt16(exactly: benchNumber(robot, "response") ?? -1),
              let tcpPort = UInt16(exactly: benchNumber(robot, "tcp") ?? -1) else {
            throw Invalid(description: "机器人链路的三个端口必须是 0...65535 的整数")
        }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        func writer(_ name: String) throws -> JSONLWriter {
            guard let writer = JSONLWriter(path: directory + "/" + name) else {
                throw Invalid(description: "无法创建证据文件 \(directory)/\(name)")
            }
            return writer
        }
        let packets = try writer("control.jsonl")
        let samples = try writer("status.jsonl")
        let fullSamples = try writer("status-full.jsonl")
        let roomEvents = try writer("room-events.jsonl")
        let commandLog = try writer("commands.jsonl")
        let markers = try writer("markers.jsonl")
        let tickLog = try writer("ticks.jsonl")
        guard let bridgeLog = TextWriter(path: directory + "/bridge.log") else {
            throw Invalid(description: "无法创建证据文件 \(directory)/bridge.log")
        }

        // 机器人链路：手动 IP 固定 127.0.0.1，只连本实例自己的模拟器；三个端口都是本实例独占的隔离端口。
        let client = DSClient()
        client.updateConfig { configuration in
            configuration.teamNumber = 0
            configuration.manualIP = "127.0.0.1"
            configuration.protocolKind = .ni
            configuration.controlPort = controlPort
            configuration.responsePort = responsePort
            configuration.tcpPort = tcpPort
        }
        // 房间：只绑回环。时间参数、驱动周期、重连间隔都用生产默认值（ADR-0017）。
        // 房间码随机源给了种子就用种子（用来取带前导零的房间码），没给就是生产用的系统随机源。
        var random = MatchRoomRandomSource.system
        if let seed = (config["roomSeed"] as? NSNumber)?.uint64Value {
            random = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed))
        }
        let room = MatchRoomConfiguration(port: 0, bind: .loopback, clock: MatchRoomSystemClock(), random: random)
        let bridge = CoreBridge(client: client, room: room)

        self.config = config
        self.identifier = identifier
        self.directory = directory
        self.client = client
        self.bridge = bridge
        self.packets = packets
        self.samples = samples
        self.fullSamples = fullSamples
        self.roomEvents = roomEvents
        self.bridgeLog = bridgeLog
        self.commandLog = commandLog
        self.markers = markers
        self.tickLog = tickLog

        // 证据钩子：控制环发出每个控制包之后、收到每个应答包时立刻取时钟，格式化与落盘排到别的线程。
        client.recordSink = { [weak self] direction, data in
            let at = benchNowNS()
            self?.packetQueue.async { self?.record(at, direction, data) }
        }
        client.tickObserver = { [weak self] trace in self?.noteTick(trace) }
    }

    private func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("instance \(identifier): \(message)\n".utf8))
        bridge.stop()
        exit(4)
    }

    // MARK: 主循环

    func run() -> Never {
        let gate = config["gate"] as? String ?? "listener"
        if gate == "probe" {
            // 显式回环探针会话：全局停机监听未就绪，但手动 IP 与已连接对端都是回环地址，按 ADR-0016 豁免。
            bridge.setProbeSession(true)
        } else {
            // 走生产门禁：监听就绪状态由本进程经壳层同一个入口上报（真实事件监听线程不在本进程里跑）。
            bridge.setGlobalStopState(.ready)
        }
        guard bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0) else {
            fail("configure 被拒")
        }
        bridge.start()
        Thread.detachNewThread { [weak self] in self?.beatLoop() }
        Thread.detachNewThread { [weak self] in self?.pumpLoop() }
        commandLog.write(["t": NSNumber(value: benchNowNS()), "event": "started", "pid": NSNumber(value: ProcessInfo.processInfo.processIdentifier),
                          "config": config])

        // 命令通道：标准输入一行一条 JSON，标准输出一行一条回复。
        while let line = readLine() {
            let received = benchNowNS()
            guard !line.isEmpty, let request = benchParse(line) else { continue }
            let identifier = request["id"]
            let quit = (request["cmd"] as? String) == "quit"
            let (ok, result) = execute(request)
            let done = benchNowNS()
            var reply: [String: Any] = ["ok": ok, "tRecv": NSNumber(value: received), "tDone": NSNumber(value: done), "result": result]
            reply["id"] = identifier
            commandLog.write(["t": NSNumber(value: done), "id": identifier ?? NSNull(), "request": request, "ok": ok,
                              "latencyNS": NSNumber(value: done &- received), "resultIsStatus": (request["cmd"] as? String) == "status"])
            print(benchJSON(reply))
            fflush(stdout)
            if quit { shutdown() }
        }
        // 标准输入关闭（编排进程没了）：按退出处理，不留使能、不占端口。
        shutdown()
    }

    /// 正常退出：先走生命周期边界（失能、中止、房间收尾），等房间的收尾落完，再停控制环。
    private func shutdown() -> Never {
        bridge.lifecycleDisable(reason: .appQuit)
        // 房主先关房再停监听、成员先离房再断链，都排在后台串行队列上：这里最多等两秒让它们发完。
        _ = benchWait(timeout: 2) {
            guard let status = benchParse(self.bridge.pollJSON()) else { return false }
            return benchText(status, "room.role") == "none"
        }
        bridge.stop()
        commandLog.write(["t": NSNumber(value: benchNowNS()), "event": "stopped"])
        stateLock.lock(); running = false; stateLock.unlock()
        Thread.sleep(forTimeInterval: 0.05)
        packetQueue.sync {}
        exit(0)
    }

    // MARK: 代劳壳层的两条线程

    private var isRunning: Bool { stateLock.lock(); defer { stateLock.unlock() }; return running }

    private func beatLoop() {
        while isRunning {
            stateLock.lock()
            let paused = beatPaused
            stateLock.unlock()
            if !paused { bridge.heartbeat() }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private func pumpLoop() {
        while isRunning {
            let at = benchNowNS()
            guard let status = benchParse(bridge.pollJSON()) else {
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            samples.write(compact(status, at: at))
            let key = changeKey(status)
            if key != lastKey {
                var entry = status
                entry["t"] = NSNumber(value: at)
                fullSamples.write(entry)
                lastKey = key
            }
            noteNewLogs(status)
            noteNewRoomEvents(status, at: at)
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    // MARK: 状态摘要

    private func compact(_ status: [String: Any], at: UInt64) -> [String: Any] {
        let robot = status["robot"] as? [String: Any] ?? [:]
        let practice = status["practice"] as? [String: Any] ?? [:]
        var line: [String: Any] = ["t": NSNumber(value: at)]
        for name in ["enabled", "estopLatched", "commState", "canEnable", "enableRefusal", "watchdogTripped", "watchdogHealthy",
                     "globalStopState", "globalStopReady", "stopGateExempt", "probeSession", "configLocked", "canStartPractice"] {
            if let value = status[name] { line[name] = value }
        }
        for (name, value) in [("mode", status["mode"]), ("alliance", status["alliance"]), ("tx", status["txCount"]), ("rx", status["rxCount"]),
                              ("robotEnabled", robot["enabled"]), ("robotEstop", robot["estop"]), ("robotCode", robot["hasRobotCode"]),
                              ("practiceActive", practice["active"]), ("practicePhase", practice["phase"])] {
            if let value { line[name] = value }
        }
        let room = status["room"] as? [String: Any] ?? [:]
        for name in ["role", "stage", "link", "roomCode", "controlsLocked", "memberID"] {
            if let value = room[name] { line["room." + name] = value }
        }
        for name in ["state", "phase", "reason", "refusal", "startIn", "remaining", "phaseRemaining", "matchID"] {
            if let value = benchPath(room, "run." + name) { line["run." + name] = value }
        }
        for name in ["consent", "canReady", "refusal"] {
            if let value = benchPath(room, "ready." + name) { line["ready." + name] = value }
        }
        for name in ["isReady", "station"] {
            if let value = benchPath(room, "local." + name) { line["local." + name] = value }
        }
        for name in ["canStart", "canAbort", "canReturnToLobby", "refusal"] {
            if let value = benchPath(room, "start." + name) { line["start." + name] = value }
        }
        for name in ["auto", "transition", "teleop"] {
            if let value = benchPath(room, "edit." + name) { line["edit." + name] = value }
        }
        if let kind = benchText(room, "snapshot.state.kind") { line["snapshot.state"] = kind }
        if let reason = benchText(room, "snapshot.state.endReason") { line["snapshot.endReason"] = reason }
        if let matchID = benchNumber(room, "snapshot.state.matchID") { line["snapshot.matchID"] = NSNumber(value: matchID) }
        for name in ["autoSeconds", "transitionSeconds", "teleopSeconds"] {
            if let value = benchPath(room, "snapshot.schedule." + name) { line["schedule." + name] = value }
        }
        if let members = benchPath(room, "snapshot.members") as? [[String: Any]] {
            line["members"] = members.map { entry -> [String: Any] in
                var member: [String: Any] = [:]
                for name in ["id", "station", "isHost", "isReady", "isConnected"] { if let value = entry[name] { member[name] = value } }
                return member
            }
        }
        return line
    }

    private func changeKey(_ status: [String: Any]) -> String {
        let room = status["room"] as? [String: Any] ?? [:]
        let fields: [Any?] = [
            status["enabled"], status["estopLatched"], status["commState"], status["watchdogTripped"], status["globalStopState"],
            benchPath(room, "role"), benchPath(room, "stage"), benchPath(room, "link"), benchPath(room, "controlsLocked"),
            benchPath(room, "run.state"), benchPath(room, "run.phase"), benchPath(room, "run.reason"), benchPath(room, "run.refusal"),
            benchPath(room, "snapshot.state.kind"), benchPath(room, "snapshot.state.endReason"), benchPath(room, "ready.consent"),
            benchPath(room, "ready.canReady"), benchPath(room, "ready.refusal"), benchPath(room, "local.isReady"),
            benchPath(room, "local.station"), benchPath(room, "edit"), benchPath(room, "snapshot.schedule"),
            benchPath(room, "snapshot.members"), status["enableRefusal"], status["configLocked"], status["probeSession"],
            status["stopGateExempt"],
        ]
        return fields.map { $0.map { "\($0)" } ?? "-" }.joined(separator: "|")
    }

    private func noteNewLogs(_ status: [String: Any]) {
        let lines = status["logs"] as? [String] ?? []
        let total = (status["logSeq"] as? NSNumber)?.uint64Value ?? 0
        let unread = Int(min(UInt64(lines.count), total &- seenLogSeq))
        guard unread > 0 else { return }
        seenLogSeq = total
        bridgeLog.append(Data(lines.suffix(unread).joined(separator: "\n").utf8 + Data([0x0A])))
    }

    private func noteNewRoomEvents(_ status: [String: Any], at: UInt64) {
        let events = benchPath(status, "room.events") as? [[String: Any]] ?? []
        for event in events {
            guard let seq = (event["seq"] as? NSNumber)?.uint64Value, seq > seenRoomEventSeq else { continue }
            seenRoomEventSeq = seq
            var line = event
            line["t"] = NSNumber(value: at)
            roomEvents.write(line)
        }
    }

    /// 控制环每个 20ms 节拍的收发概况：只在「正常 / 没发出 / 没应答 / 未连接」之间切换时记一笔。
    private func noteTick(_ trace: DSClient.TickTrace) {
        let kind: String
        if !trace.connected { kind = "disconnected" } else if !trace.sent { kind = "notSent" } else if trace.responses == 0 { kind = "noResponse" } else { kind = "ok" }
        guard kind != lastTickKind else { return }
        lastTickKind = kind
        tickLog.write(["t": NSNumber(value: benchNowNS()), "loopAt": NSNumber(value: trace.at), "kind": kind,
                       "sent": trace.sent, "responses": NSNumber(value: trace.responses), "connected": trace.connected, "target": trace.target])
    }

    // MARK: 控制包与应答包

    private func record(_ at: UInt64, _ direction: RecordedDirection, _ data: Data) {
        switch direction {
        case .controlOut:
            let hex = benchHex(data)
            stateLock.lock()
            let fault = evidenceFault
            stateLock.unlock()
            // 负对照：按编排器的要求把这份记录弄坏（见 Orchestrator 的 negativeControl）。只改写下来的行，不碰控制环；
            // 动过手脚的行都带 forged 标记，一眼看得出不是控制环发的。
            if fault == "stop-recording" { return }
            guard let packet = NICodec.decodeControl(data) else {
                packets.write(["t": NSNumber(value: at), "dir": "controlOut", "decoded": false, "bytes": NSNumber(value: data.count), "hex": hex])
                return
            }
            var line: [String: Any] = ["t": NSNumber(value: at), "dir": "controlOut", "seq": NSNumber(value: packet.seq),
                                       "enabled": packet.control.enabled, "estop": packet.control.estop,
                                       "mode": NSNumber(value: packet.control.mode.rawValue), "alliance": NSNumber(value: packet.alliance.rawValue),
                                       "restartCode": packet.request.restartCode, "rebootRoboRIO": packet.request.rebootRoboRIO,
                                       "bytes": NSNumber(value: data.count), "hex": hex]
            if fault == "undecodable" {
                for key in ["seq", "enabled", "estop", "mode", "alliance", "restartCode", "rebootRoboRIO"] { line.removeValue(forKey: key) }
                line["decoded"] = false
            }
            if fault == "missing-timestamp" { line.removeValue(forKey: "t") }
            if let fault { line["forged"] = "negativeControl:" + fault }
            packets.write(line)
        case .responseIn:
            let hex = benchHex(data)
            guard let packet = NICodec.decodeResponse(data) else {
                packets.write(["t": NSNumber(value: at), "dir": "responseIn", "decoded": false, "bytes": NSNumber(value: data.count), "hex": hex])
                return
            }
            packets.write(["t": NSNumber(value: at), "dir": "responseIn", "seq": NSNumber(value: packet.seq),
                           "enabled": packet.status.enabled, "estop": packet.status.estop,
                           "mode": NSNumber(value: packet.status.mode.rawValue), "bytes": NSNumber(value: data.count), "hex": hex])
        case .tcpOut:
            packets.write(["t": NSNumber(value: at), "dir": "tcpOut", "bytes": NSNumber(value: data.count)])
        case .tcpIn:
            packets.write(["t": NSNumber(value: at), "dir": "tcpIn", "bytes": NSNumber(value: data.count)])
        }
    }

    // MARK: 命令

    private func execute(_ request: [String: Any]) -> (Bool, Any) {
        switch request["cmd"] as? String ?? "" {
        case "ping":
            return (true, ["t": NSNumber(value: benchNowNS())])
        case "status":
            return (true, benchParse(bridge.pollJSON()) ?? [:])
        case "room":
            let operation = request["op"] as? String ?? ""
            let arguments = request["args"] as? [String: Any] ?? [:]
            let answer = bridge.roomCall(operation, jsonArguments: benchJSON(arguments))
            return (true, benchParse(answer) ?? ["ok": false, "code": "bridgeError", "detail": answer])
        case "globalStop":
            let name = request["state"] as? String ?? ""
            guard let state = [("ready", CoreBridge.GlobalStopState.ready), ("permissionRequired", .permissionRequired),
                               ("listenerUnavailable", .listenerUnavailable), ("secureInput", .secureInput),
                               ("notSupported", .notSupported), ("notReported", .notReported)]
                .first(where: { $0.0 == name })?.1 else { return (false, "未知的全局停机监听状态：\(name)") }
            bridge.setGlobalStopState(state)
            return (true, name)
        case "probe":
            bridge.setProbeSession((request["enabled"] as? Bool) ?? false)
            return (true, NSNull())
        case "stopKey":
            guard let key = [("space", CoreBridge.StopKey.space), ("enter", .enter), ("backspace", .backspace)]
                .first(where: { $0.0 == (request["key"] as? String ?? "") })?.1 else { return (false, "未知的停机键") }
            let source: CoreBridge.StopKeySource = (request["source"] as? String) == "global" ? .global : .foreground
            let handled = bridge.handleStopKey(key, source: source, textFocused: (request["textFocused"] as? Bool) ?? false,
                                               commandModified: (request["commandModified"] as? Bool) ?? false)
            return (true, handled)
        case "disable":
            bridge.triggerDisable()
            return (true, NSNull())
        case "estop":
            bridge.triggerEstop()
            return (true, NSNull())
        case "astop":
            bridge.triggerAutonomousStop()
            return (true, NSNull())
        case "clearEstop":
            bridge.clearEstop()
            return (true, NSNull())
        case "lifecycle":
            guard let name = request["reason"] as? String,
                  let reason = [("appQuit", CoreBridge.LifecycleReason.appQuit), ("systemSleep", .systemSleep),
                                ("screenLocked", .screenLocked), ("userSwitch", .userSwitch),
                                ("displaySleep", .displaySleep), ("windowClosed", .windowClosed)]
                    .first(where: { $0.0 == name })?.1 else { return (false, "未知的生命周期原因") }
            bridge.lifecycleDisable(reason: reason)
            return (true, name)
        case "control":
            bridge.setControl(enabled: (request["enabled"] as? Bool) ?? false, estop: (request["estop"] as? Bool) ?? false,
                              mode: benchNumber(request, "mode") ?? 0, alliance: benchNumber(request, "alliance") ?? 0)
            return (true, NSNull())
        case "practiceStart":
            let configuration = request["config"] as? [String: Any] ?? [:]
            return (true, bridge.practiceStart(json: benchJSON(configuration)))
        case "practiceStop":
            bridge.practiceStop()
            return (true, NSNull())
        case "beat":
            stateLock.lock()
            beatPaused = (request["pause"] as? Bool) ?? false
            stateLock.unlock()
            return (true, NSNull())
        case "gateOverride":
            let name = request["refusal"] as? String
            bridge.setRoomGateOverrideForTest(name.flatMap { CoreBridge.Refusal(rawValue: $0) })
            return (true, name.map { $0 as Any } ?? NSNull())
        case "configure":
            return (true, bridge.configure(team: Int32(benchNumber(request, "team") ?? 0),
                                           manualIP: request["manualIP"] as? String, protocolKind: Int32(benchNumber(request, "protocolKind") ?? 0)))
        case "refresh":
            bridge.refreshConnection()
            return (true, NSNull())
        case "injectResponse":
            // 测试直接注入一条机器人应答（CoreBridge.handleClientEvent 是 DSClient 事件的唯一入口）。
            bridge.handleClientEvent(.response(Self.responsePacket(estop: (request["estop"] as? Bool) ?? false)))
            return (true, NSNull())
        case "mark":
            let at = benchNowNS()
            markers.write(["t": NSNumber(value: at), "label": request["label"] as? String ?? ""])
            return (true, ["t": NSNumber(value: at)])
        case "evidenceFault":
            return evidenceFault(request["fault"] as? String ?? "")
        case "quit":
            return (true, "quitting")
        default:
            return (false, "未知的命令：\(request["cmd"] ?? "")")
        }
    }

    // MARK: 证据故障（负对照）

    /// 往本实例的证据记录里做手脚，证明编排器的断言读的确实是这份记录、而且能被弄失败。
    /// 只动 control.jsonl：不改控制环、不改桥接层，机器人链路上发的包一个都不变。
    /// 动过手脚的行都带 `forged` 字段；三种持续型的（之后每个控制包都受影响）由 `clear` 恢复。
    private func evidenceFault(_ fault: String) -> (Bool, Any) {
        switch fault {
        case let name where name.hasPrefix("forged-enable"):
            // 追加一行像模像样的使能控制包：字节是真的按协议编出来的，时刻取现在
            var control = ControlWord()
            control.enabled = true
            control.mode = .teleoperated
            let wire = NICodec.controlPacket(seq: 0, control: control, request: RequestWord(), alliance: .red1, joysticks: [])
            packets.write(["t": NSNumber(value: benchNowNS()), "dir": "controlOut", "seq": NSNumber(value: 0),
                           "enabled": true, "estop": false, "mode": NSNumber(value: 0), "alliance": NSNumber(value: 0),
                           "restartCode": false, "rebootRoboRIO": false, "bytes": NSNumber(value: wire.count),
                           "hex": benchHex(wire), "forged": "negativeControl:" + name])
        case "corrupt-line":
            packets.write(line: "{\"alliance\":0,\"bytes\":1024,\"dir\":\"controlOut\",\"enab")
        case "clear":
            stateLock.lock()
            evidenceFault = nil
            stateLock.unlock()
        case let name where ["missing-timestamp", "undecodable", "stop-recording"].contains(where: { name.hasPrefix($0) }):
            // 持续型：记下是哪一种，之后每个控制包记录都照它改写（见 record）
            stateLock.lock()
            evidenceFault = ["missing-timestamp", "undecodable", "stop-recording"].first { name.hasPrefix($0) }
            stateLock.unlock()
        default:
            return (false, "未知的证据故障：\(fault)")
        }
        return (true, fault)
    }

    private static func responsePacket(estop: Bool) -> NICodec.ResponsePacket {
        var writer = ByteWriter()
        writer.u16be(1)
        writer.u8(NICodec.commVersion)
        var status = RobotStatus()
        status.estop = estop
        status.enabled = false
        status.mode = .teleoperated
        writer.u8(status.raw)
        var trace = RobotTrace()
        trace.isRoboRIO = true
        trace.disabled = true
        writer.u8(trace.raw)
        writer.u16be(0x0C40)
        writer.u8(0)
        return NICodec.decodeResponse(writer.data)!
    }
}
