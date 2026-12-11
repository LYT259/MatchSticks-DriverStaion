import Foundation

// MARK: - AI CLI 的控制类命令（AI CLI Phase 2，ADR-0023）
//
// 命令引擎的一部分：sim start/stop、mode set、enable、disable、input set/clear、nt set、practice start/stop、
// run-step，以及 sim start 背后的 daemon。
//
// 次序固定：先在本地把参数校验完（不合格的请求连宿主都不碰），再连宿主，再发一条结构化请求。
// 控制类命令默认只认无头宿主；--endpoint 指名了就只连它，也不替调用方拉守护进程。
//
// 阻塞中的命令（enable、practice start、run-step）都自带三条停机路径，每一条都先失能再退出：
// - 收到 SIGINT / SIGTERM：自己发 disable，再以 ABORTED_BY_HUMAN 退出；
// - 自己被杀：会话一断，宿主那边立刻失能归零；
// - 启动自己的进程没了：同第一条。

private final class AICLIStreamStopMonitor: @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let condition = NSCondition()
        var finished = false
        var exited = false
        var reason: String?
    }

    private let state = State()
    private let thread: Thread

    init(context: AICLI.Context, client: AIIPCClient) {
        let state = self.state
        thread = Thread {
            defer {
                state.condition.lock()
                state.exited = true
                state.condition.broadcast()
                state.condition.unlock()
            }
            while true {
                if let reason = AICLI.stopReason(context) {
                    state.condition.lock()
                    state.reason = reason
                    state.condition.unlock()
                    client.close()
                    return
                }
                state.condition.lock()
                if !state.finished { _ = state.condition.wait(until: Date(timeIntervalSinceNow: 0.01)) }
                let done = state.finished
                state.condition.unlock()
                if done { return }
            }
        }
        thread.qualityOfService = .userInitiated
    }

    func start() { thread.start() }

    @discardableResult
    func finish() -> String? {
        state.condition.lock()
        state.finished = true
        state.condition.broadcast()
        let deadline = Date(timeIntervalSinceNow: 0.2)
        while !state.exited, state.condition.wait(until: deadline) {}
        let stored = state.reason
        state.condition.unlock()
        return stored
    }
}

extension AICLI {
    // MARK: 参数（解析期就报出来的错）

    /// 有限的正数秒数，不超过护栏的绝对上限。
    static func seconds(_ text: String, message: String) throws -> Double {
        guard let value = Double(text), value.isFinite, value > 0, value <= AIGuardrails.maximumEnableDurationSeconds else {
            throw Failure(code: .invalidArgument, message: message)
        }
        return value
    }

    static func modeName(_ text: String) throws -> String {
        guard let mode = AIRobotMode(rawValue: text), mode != .practice else {
            throw Failure(code: .invalidArgument, message: "invalid_mode")
        }
        return mode.rawValue
    }

    static func portNumber(_ text: String, message: String, range: ClosedRange<Int> = 1...65_535) throws -> Int {
        guard let value = Int(text), range.contains(value) else { throw Failure(code: .invalidArgument, message: message) }
        return value
    }

    static func topicName(_ text: String) throws -> String {
        guard AIPolicy.isValidTopicName(text) else { throw Failure(code: .invalidArgument, message: "invalid_topic") }
        return text
    }

    /// 逗号分隔的轴值：每个都是有限数，最多 12 根。
    static func axisValues(_ text: String) throws -> [Double] {
        let values = try text.split(separator: ",", omittingEmptySubsequences: false).map { piece -> Double in
            guard let value = Double(piece), value.isFinite else { throw Failure(code: .invalidArgument, message: "invalid_axes") }
            return value
        }
        guard !values.isEmpty, values.count <= AIVirtualJoystick.maximumAxes else {
            throw Failure(code: .invalidArgument, message: "invalid_axes")
        }
        return values
    }

    /// 逗号分隔的按键号（1...64）→ 位掩码，第 n 位是按钮 n+1。
    static func buttonMask(_ text: String) throws -> UInt64 {
        var mask: UInt64 = 0
        for piece in text.split(separator: ",", omittingEmptySubsequences: false) {
            guard let button = Int(piece), (1...64).contains(button) else {
                throw Failure(code: .invalidArgument, message: "invalid_buttons")
            }
            mask |= 1 << UInt64(button - 1)
        }
        return mask
    }

    /// 逗号分隔的 POV 角度（-1 或 0...359），最多 12 个。
    static func povValues(_ text: String) throws -> [Int] {
        let values = try text.split(separator: ",", omittingEmptySubsequences: false).map { piece -> Int in
            guard let angle = Int(piece), (-1...359).contains(angle) else {
                throw Failure(code: .invalidArgument, message: "invalid_povs")
            }
            return angle
        }
        guard !values.isEmpty, values.count <= AIVirtualJoystick.maximumPOVs else {
            throw Failure(code: .invalidArgument, message: "invalid_povs")
        }
        return values
    }

    private static func stringArrayValues(_ text: String) throws -> [String] {
        var values: [String] = []
        var current = ""
        var escaped = false
        for character in text {
            if escaped {
                guard character == "," || character == "\\" else {
                    throw Failure(code: .invalidArgument, message: "invalid_value")
                }
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "," {
                values.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        guard !escaped else { throw Failure(code: .invalidArgument, message: "invalid_value") }
        values.append(current)
        return values
    }

    /// 命令行文本 → 带类型的 NT4 值。类型不认识是 invalid_type，认识而值对不上是 invalid_value。
    /// 数组用逗号分隔；空串是空数组。字符串数组里没法原样放逗号与反斜杠，用 \, 与 \\ 转义。
    static func ntValue(type: String, text: String) throws -> AIJSON {
        guard NT4Client.Value.writableTypeNames.contains(type) else {
            throw Failure(code: .invalidArgument, message: "invalid_type")
        }
        func scalar(_ kind: String, _ piece: String) throws -> AIJSON {
            func badValue() -> Failure { Failure(code: .invalidArgument, message: "invalid_value") }
            switch kind {
            case "boolean":
                guard piece == "true" || piece == "false" else { throw badValue() }
                return .bool(piece == "true")
            case "double", "float":
                guard let value = Double(piece), value.isFinite else { throw badValue() }
                return .double(value)
            case "int":
                guard let value = Int64(piece) else { throw badValue() }
                return .int(value)
            case "string":
                return .string(piece)
            case "raw":
                guard Data(base64Encoded: piece) != nil else { throw badValue() }
                return ["base64": .string(piece)]
            default:
                throw Failure(code: .invalidArgument, message: "invalid_type")
            }
        }
        if type.hasSuffix("[]") {
            let element = String(type.dropLast(2))
            if text.isEmpty { return [] }
            if element == "string" { return .array(try stringArrayValues(text).map(AIJSON.string)) }
            return .array(try text.split(separator: ",", omittingEmptySubsequences: false).map { try scalar(element, String($0)) })
        }
        return try scalar(type, text)
    }

    /// run-step 的一笔写入：/topic=type:value。
    static func writeSpec(_ spec: String) throws -> AIJSON {
        guard let equals = spec.firstIndex(of: "=") else { throw Failure(code: .invalidArgument, message: "invalid_param") }
        let topic = String(spec[..<equals])
        guard AIPolicy.isValidTopicName(topic) else { throw Failure(code: .invalidArgument, message: "invalid_topic") }
        let rest = spec[spec.index(after: equals)...]
        guard let colon = rest.firstIndex(of: ":") else { throw Failure(code: .invalidArgument, message: "invalid_param") }
        let type = String(rest[..<colon])
        let value = try ntValue(type: type, text: String(rest[rest.index(after: colon)...]))
        return ["topic": .string(topic), "type": .string(type), "value": value]
    }

    /// run-step 的 --input：axes=0.3,-0.2,buttons=1,3,povs=90,slot=0。逗号后面不带等号的值归上一个键。
    static func inputSpec(_ text: String) throws -> AIJSON {
        var pieces: [(key: String, value: String)] = []
        for token in text.split(separator: ",", omittingEmptySubsequences: false) {
            if let equals = token.firstIndex(of: "=") {
                pieces.append((String(token[..<equals]), String(token[token.index(after: equals)...])))
            } else {
                // 延续上一个键的列表：补一个逗号拼回去
                guard var last = pieces.last else { throw Failure(code: .invalidArgument, message: "invalid_input") }
                _ = pieces.popLast()
                last.value += "," + token
                pieces.append(last)
            }
        }
        guard !pieces.isEmpty else { throw Failure(code: .invalidArgument, message: "invalid_input") }
        var input: [String: AIJSON] = [:]
        for (key, value) in pieces {
            switch key {
            case "slot":
                guard let slot = Int(value), (0..<AIVirtualInputState.slotCount).contains(slot) else {
                    throw Failure(code: .invalidArgument, message: "invalid_slot")
                }
                input["slot"] = .int(Int64(slot))
            case "axes": input["axes"] = .array(try axisValues(value).map { .double($0) })
            case "buttons": input["buttons"] = .int(Int64(bitPattern: try buttonMask(value)))
            case "povs": input["povs"] = .array(try povValues(value).map { .int(Int64($0)) })
            default:
                throw Failure(code: .invalidArgument, message: "invalid_input")
            }
        }
        return .object(input)
    }

    // MARK: 宿主

    /// 连控制宿主。没有无头宿主时把「先 sim start」的提示带上。
    static func openControlHost(_ invocation: Invocation, _ context: Context) -> Result<AIIPCClient, Failure> {
        switch openHost(invocation, context, control: true) {
        case .success(let client):
            return .success(client)
        case .failure(var failure):
            if failure.code == .unavailable, failure.message == "desktop_host_not_running" {
                failure.data = ["hint": .string("run sim start first")]
            }
            return .failure(failure)
        }
    }

    static func controlCall(_ method: String, params: AIJSON = [:], _ invocation: Invocation, _ context: Context,
                            _ out: Emitter) -> Int32 {
        let client: AIIPCClient
        switch openControlHost(invocation, context) {
        case .success(let opened): client = opened
        case .failure(let failure): return out.fail(failure)
        }
        defer { client.close() }
        return hostCall(client, method, params: params, out)
    }

    /// 停机原因：收到了信号，或者启动自己的进程没了。
    static func stopReason(_ context: Context) -> String? {
        if context.stopRequested() { return "stopped_by_signal" }
        if context.callerGone() { return "caller_exited" }
        return nil
    }

    /// 分片睡，期间盯着停机条件。返回停机原因，nil 表示睡满了也没人要求停。
    static func pauseControl(seconds: TimeInterval, _ context: Context) -> String? {
        var remaining = seconds
        while remaining > 0 {
            if let reason = stopReason(context) { return reason }
            let slice = min(remaining, 0.05)
            Thread.sleep(forTimeInterval: slice)
            remaining -= slice
        }
        return stopReason(context)
    }

    /// 续约节奏：租约间隔的三分之一，夹在 50ms 与 500ms 之间。
    static func renewalCadence(status: AIJSON) -> TimeInterval {
        guard let deadline = status["lease"]["renewalDeadline"].doubleValue,
              let started = status["lease"]["startedAt"].doubleValue else { return 0.5 }
        return min(0.5, max(0.05, (deadline - started) / 3))
    }

    // MARK: 简单命令

    static func commandModeSet(_ word: String, _ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        let mode: String
        do {
            mode = try modeName(word)
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        return controlCall("mode.set", params: ["mode": .string(mode)], invocation, context, out)
    }

    static func commandNTSet(_ topic: String, _ type: String, _ text: String, _ invocation: Invocation,
                             _ context: Context, _ out: Emitter) -> Int32 {
        let params: AIJSON
        do {
    params = ["topic": .string(try topicName(topic)), "type": .string(type), "value": try ntValue(type: type, text: text)]
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        return controlCall("nt.set", params: params, invocation, context, out)
    }

    static func commandInputSet(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        var params: [String: AIJSON] = [:]
        do {
            if let text = invocation.values["slot"] {
                guard let slot = Int(text), (0..<AIVirtualInputState.slotCount).contains(slot) else {
                    throw Failure(code: .invalidArgument, message: "invalid_slot")
                }
                params["slot"] = .int(Int64(slot))
            }
            if let text = invocation.values["axes"] { params["axes"] = .array(try axisValues(text).map { .double($0) }) }
            if let text = invocation.values["buttons"] { params["buttons"] = .int(Int64(bitPattern: try buttonMask(text))) }
            if let text = invocation.values["povs"] { params["povs"] = .array(try povValues(text).map { .int(Int64($0)) }) }
            guard params.keys.contains(where: { ["axes", "buttons", "povs"].contains($0) }) else {
                throw Failure(code: .invalidArgument, message: "input_set_needs_values")
            }
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        return controlCall("input.set", params: .object(params), invocation, context, out)
    }

    static func commandInputClear(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        var params: [String: AIJSON] = [:]
        if let text = invocation.values["slot"] {
            guard let slot = Int(text), (0..<AIVirtualInputState.slotCount).contains(slot) else {
                return out.fail(Failure(code: .invalidArgument, message: "invalid_slot"))
            }
            params["slot"] = .int(Int64(slot))
        }
        return controlCall("input.clear", params: .object(params), invocation, context, out)
    }

    static func commandControlCall(_ method: String, _ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        controlCall(method, invocation, context, out)
    }

    // MARK: sim start / stop 与 daemon

    static func commandSimStart(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        var params: [String: AIJSON] = [:]
        do {
            if let text = invocation.values["plant"] {
                guard AISimPlantKind(rawValue: text) != nil else { throw Failure(code: .invalidArgument, message: "invalid_plant") }
                params["plant"] = .string(text)
            }
            if let text = invocation.values["seed"] {
                guard let seed = UInt64(text), seed <= 9_007_199_254_740_991 else { throw Failure(code: .invalidArgument, message: "invalid_seed") }
                params["seed"] = .int(Int64(seed))
            }
            if let text = invocation.values["sim"] {
                guard ["auto", "external", "embedded"].contains(text) else { throw Failure(code: .invalidArgument, message: "invalid_simulator") }
                params["simulator"] = .string(text)
            }
            // 端口给了就先验，有没有 --host 都一样：非法的端口不因为少给了别的选项而换一个说法
            let port = try invocation.values["port"].map { try portNumber($0, message: "invalid_port") }
            let ntPort = try invocation.values["nt-port"].map { try portNumber($0, message: "invalid_nt_port") }
            let tcpPort = try invocation.values["tcp-port"].map { try portNumber($0, message: "invalid_tcp_port", range: 0...65_535) }
            if let host = invocation.values["host"] {
                guard let port, let ntPort else { throw Failure(code: .invalidArgument, message: "host_needs_ports") }
                params["host"] = .string(host)
                params["controlPort"] = .int(Int64(port))
                params["ntPort"] = .int(Int64(ntPort))
                if let tcpPort { params["tcpPort"] = .int(Int64(tcpPort)) }
            } else if port != nil || ntPort != nil || tcpPort != nil {
                // 没有 --host，这些端口说的是谁的
                throw Failure(code: .invalidArgument, message: "host_required")
            }
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }

        // 指名了端点就只连它：不替调用方拉守护进程（守护进程听的是默认的无头端点，不是这个）
        var spawned: (pid: Int32, log: String?)?
        let client: AIIPCClient
        if invocation.values["endpoint"] != nil {
            switch openControlHost(invocation, context) {
            case .success(let opened): client = opened
            case .failure(let failure): return out.fail(failure)
            }
        } else {
            switch openControlHost(invocation, context) {
            case .success(let opened): client = opened
            case .failure(let failure):
                guard failure.code == .unavailable, failure.message == "desktop_host_not_running" else { return out.fail(failure) }
                // 没有无头宿主：拉起一个，再等它把端点绑好
                switch spawnDaemon(context) {
                case .success(let daemon): spawned = daemon
                case .failure(let spawnFailure): return out.fail(spawnFailure)
                }
                switch awaitHeadlessHost(invocation, context) {
                case .success(let opened): client = opened
                case .failure(let waitFailure):
                    return out.fail(Failure(code: .unavailable, message: "daemon_start_failed",
                                            detail: waitFailure.message, data: ["log": .string(spawned?.log ?? "")]))
                }
            }
        }
        defer { client.close() }
        do {
            var result = try client.call("sim.start", params: .object(params))
            if let spawned {
                var object = result.objectValue ?? [:]
                object["daemon"] = ["pid": .int(Int64(spawned.pid)), "log": .string(spawned.log ?? "")] as AIJSON
                result = .object(object)
            }
            return out.succeed(result)
        } catch let failure as AIIPCClient.Failure {
            return out.fail(hostFailure(failure))
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
    }

    /// 拉起无头宿主：同一个可执行文件的 daemon。它的 stderr 进端点目录下的 ai-cli-headless.log，排障用。
    /// 只认 CLI 自己的名字。别的程序链进 DSCore 跑 AICLI 时（比如测试程序），绝不去拉起「守护进程」——
    /// 那等于把那个程序再跑一遍。
    static let daemonExecutableNames: Set<String> = [
        "MatchSticksDriverStaionCLI", "MatchSticksDriverStaionCLI.exe", "msds-ai-cli", "msds-ai-cli.exe",
    ]

    static func spawnDaemon(_ context: Context) -> Result<(pid: Int32, log: String?), Failure> {
        guard let executable = context.executablePath ?? Bundle.main.executablePath, !executable.isEmpty,
              daemonExecutableNames.contains(URL(fileURLWithPath: executable).lastPathComponent) else {
            return .failure(Failure(code: .unavailable, message: "daemon_executable_unknown"))
        }
        #if os(Windows)
        let spawned = AIHeadlessProcess.spawnDetachedDaemon(executable: executable)
        guard spawned.error == 0 else {
            return .failure(Failure(code: .unavailable, message: "daemon_spawn_failed", detail: "win32_error_\(spawned.error)"))
        }
        return .success((spawned.pid, nil))
        #else
        var logPath: String?
        var logHandle: FileHandle?
        let logURL = URL(fileURLWithPath: AILocalEndpoint.headless(environment: context.environment).directory)
            .appendingPathComponent("ai-cli-headless.log")
        if FileManager.default.fileExists(atPath: logURL.path)
            || FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            if let handle = FileHandle(forWritingAtPath: logURL.path) {
                _ = try? handle.seekToEnd()
                logHandle = handle
                logPath = logURL.path
            }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["daemon"]
        process.environment = ProcessInfo.processInfo.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = logHandle ?? FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .failure(Failure(code: .unavailable, message: "daemon_spawn_failed", detail: "\(error)"))
        }
        // 父进程这一份写端用完就关：日志句柄归 daemon 自己
        try? logHandle?.close()
        return .success((process.processIdentifier, logPath))
        #endif
    }

    /// 等无头宿主把端点绑好。
    static func awaitHeadlessHost(_ invocation: Invocation, _ context: Context) -> Result<AIIPCClient, Failure> {
        let deadline = DispatchTime.now() + .seconds(8)
        var last = Failure(code: .unavailable, message: "desktop_host_not_running")
        while DispatchTime.now() < deadline {
            switch openControlHost(invocation, context) {
            case .success(let client): return .success(client)
            case .failure(let failure): last = failure
            }
            pause(milliseconds: 100)
        }
        return .failure(last)
    }

    /// 守护进程：无头宿主的进程形态。脱离终端，绑默认无头端点，空闲到点或收到信号才退出。
    static func commandDaemon(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        _ = invocation
        AIProcessSignals.detachFromTerminal()
        var options = AIHeadlessHost.Options()
        options.environment = context.environment
        let host: AIHeadlessHost
        do {
            host = try AIHeadlessHost(options: options)
            try host.start()
        } catch {
            return out.fail(Failure(code: .unavailable, message: "daemon_start_failed", detail: "\(error)"))
        }
        out.emit(["ok": true, "result": ["listening": .string(host.endpoint.address), "policySource": host.policySource.json]])
        let reason = host.runUntilExit(shouldExit: context.stopRequested)
        host.stop()
        out.emit(["ok": true, "result": ["exit": .string(reason.rawValue)]])
        return 0
    }

    // MARK: 阻塞中的控制命令

    /// enable：申请租约后阻塞，按租约间隔的三分之一续约，每半秒出一帧状态；到点、被停或租约被收走时收尾。
    static func commandEnable(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        let duration: Double
        let mode: String
        do {
            guard let text = invocation.values["duration"] else {
                throw Failure(code: .invalidArgument, message: "enable_duration_required")
            }
            duration = try seconds(text, message: "invalid_duration")
            if let text = invocation.values["mode"] { mode = try modeName(text) } else { mode = "teleop" }
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        let client: AIIPCClient
        switch openControlHost(invocation, context) {
        case .success(let opened): client = opened
        case .failure(let failure): return out.fail(failure)
        }
        defer { client.close() }
        do {
            var status = try client.call("enable", params: ["mode": .string(mode), "duration": .double(duration)])["status"]
            guard let leaseID = status["lease"]["id"].intValue else { throw Failure(code: .notConnected, message: "robot_not_enabled") }
            let started = AIControlPlane.monotonic()
            var stop: String?
            var ended: String?
            while true {
                out.emit(["ok": true, "final": false, "result": status])
                let remaining = duration - (AIControlPlane.monotonic() - started)
                // 租约的硬停点比请求的时长晚 1s（见 AIControlPlane.leaseSlackSeconds），所以这里可以跑满时长再收尾
                if remaining <= 0.05 { break }
                if let reason = pauseControl(seconds: min(renewalCadence(status: status), remaining), context) {
                    stop = reason
                    break
                }
                status = try client.call("lease.renew", params: ["leaseId": .int(leaseID)])["status"]
                if status["lease"] == .null {
                    ended = status["lastEnd"]["reason"].stringValue
                    break
                }
            }
            // 租约还在就自己收掉；带上停机原因，审计里分得清「到点」与「被停」
            let final = try client.call("disable", params: stop.map { ["reason": .string($0)] } ?? [:])
            if let stop { return out.fail(Failure(code: .abortedByHuman, message: stop, data: final)) }
            // 末帧标 final：它与前面的状态帧是同一条流。状态取收尾之后的，不该还写着使能中
            let settled = (try? client.call("status"))?["snapshot"] ?? status
            out.emit(["ok": true, "final": true, "result": ["ended": .string(ended ?? "duration_elapsed"),
                                                             "lastEnd": final["lastEnd"], "status": settled]])
            return 0
        } catch let failure as AIIPCClient.Failure {
            return out.fail(hostFailure(failure))
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
    }

    /// practice start：一份租约覆盖全程。按时序器的节奏续约、出帧，序列结束或被停时收尾。
    static func commandPracticeStart(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        var params: [String: AIJSON] = [:]
        do {
            if let text = invocation.values["countdown"] {
                guard let value = Double(text), value.isFinite, (0...30).contains(value) else {
                    throw Failure(code: .invalidArgument, message: "invalid_countdown")
                }
                params["countdown"] = .double(value)
            }
            if let text = invocation.values["auto"] {
                guard let value = Double(text), value.isFinite, (0...60).contains(value) else {
                    throw Failure(code: .invalidArgument, message: "invalid_auto")
                }
                params["auto"] = .double(value)
            }
            if let text = invocation.values["teleop"] {
                guard let value = Double(text), value.isFinite, (1...600).contains(value) else {
                    throw Failure(code: .invalidArgument, message: "invalid_teleop")
                }
                params["teleop"] = .double(value)
            }
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        let client: AIIPCClient
        switch openControlHost(invocation, context) {
        case .success(let opened): client = opened
        case .failure(let failure): return out.fail(failure)
        }
        defer { client.close() }
        do {
            var status = try client.call("practice.start", params: .object(params))["status"]
            guard let leaseID = status["lease"]["id"].intValue else { throw Failure(code: .notConnected, message: "robot_not_enabled") }
            var stop: String?
            var lastEnd: AIJSON = .null
            while true {
                out.emit(["ok": true, "final": false, "result": status])
                if let reason = pauseControl(seconds: min(renewalCadence(status: status), 0.5), context) {
                    stop = reason
                    break
                }
                status = try client.call("lease.renew", params: ["leaseId": .int(leaseID)])["status"]
                if status["lease"] == .null {
                    lastEnd = status["lastEnd"]
                    break
                }
            }
            let final = try client.call("disable", params: stop.map { ["reason": .string($0)] } ?? [:])
            if let stop { return out.fail(Failure(code: .abortedByHuman, message: stop, data: final)) }
            let settled = (try? client.call("status"))?["snapshot"] ?? status
            out.emit(["ok": true, "final": true, "result": ["ended": .string(lastEnd["reason"].stringValue ?? "practice_finished"),
                                                             "lastEnd": final["lastEnd"], "status": settled]])
            return 0
        } catch let failure as AIIPCClient.Failure {
            return out.fail(hostFailure(failure))
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
    }

    /// run-step：试验在宿主里跑，这里只把帧转出去。中途被停就断开会话——宿主那边会话一断立即失能。
    static func commandRunStep(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        let params: AIJSON
        do {
            guard let durationText = invocation.values["duration"] else {
                throw Failure(code: .invalidArgument, message: "duration_required")
            }
            let duration = try seconds(durationText, message: "invalid_duration")
            var object: [String: AIJSON] = ["duration": .double(duration)]
            if let text = invocation.values["mode"] { object["mode"] = .string(try modeName(text)) }
            let presets = try (invocation.lists["set"] ?? []).map(writeSpec)
            if !presets.isEmpty { object["params"] = .array(presets) }
            if let spec = invocation.values["step"] { object["step"] = try writeSpec(spec) }
            if let text = invocation.values["settle-ms"] {
                guard let value = Int(text), (0...2_000).contains(value), value % 20 == 0 else {
                    throw Failure(code: .invalidArgument, message: "invalid_settle_ms")
                }
                object["settleTicks"] = .int(Int64(value / 20))
            }
            if let text = invocation.values["input"] { object["input"] = try inputSpec(text) }
            let topics = try (invocation.lists["sample"] ?? []).map(topicName)
            if !topics.isEmpty { object["topics"] = .array(topics.map(AIJSON.string)) }
            if let text = invocation.values["interval-ms"] {
                guard let value = Int(text), (20...1_000).contains(value), value % 20 == 0 else {
                    throw Failure(code: .invalidArgument, message: "invalid_interval_ms")
                }
                object["sampleIntervalTicks"] = .int(Int64(value / 20))
            }
            if let text = invocation.values["response"] { object["response"] = .string(try topicName(text)) }
            if let text = invocation.values["setpoint"] {
                guard let value = Double(text), value.isFinite else { throw Failure(code: .invalidArgument, message: "invalid_setpoint") }
                object["setpoint"] = .double(value)
            }
            params = .object(object)
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        let client: AIIPCClient
        switch openControlHost(invocation, context) {
        case .success(let opened): client = opened
        case .failure(let failure): return out.fail(failure)
        }
        let monitor = AICLIStreamStopMonitor(context: context, client: client)
        monitor.start()
        defer { monitor.finish(); client.close() }
        do {
            try client.stream("run.step", params: params) { result, final in
                out.emit(["ok": true, "final": .bool(final), "result": result])
            }
            if let reason = monitor.finish() ?? stopReason(context) {
                return out.fail(Failure(code: .abortedByHuman, message: reason))
            }
            return 0
        } catch let failure as AIIPCClient.Failure {
            if let reason = monitor.finish() ?? stopReason(context) {
                return out.fail(Failure(code: .abortedByHuman, message: reason))
            }
            return out.fail(hostFailure(failure))
        } catch {
            if let reason = monitor.finish() ?? stopReason(context) {
                return out.fail(Failure(code: .abortedByHuman, message: reason))
            }
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
    }
}
