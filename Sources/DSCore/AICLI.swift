import Foundation

// MARK: - AI 专用 CLI 的命令引擎（AI CLI Phase 1，ADR-0022）
//
// 引擎放在 DSCore 里，测试可以进程内调用；可执行 target 的 main.swift 只负责进程的进出。
//
// 约定：
// - stdout 只输出 JSON：一次性命令一行，流式命令每帧一行（NDJSON）。出错也是一行 JSON，带稳定的错误码。
// - stderr 只输出诊断文本。没有颜色，没有交互提示。
// - 退出码取自错误码：0 成功，其余见 schema 的 errorCodes。
// - 只读命令由 CLI 自己或经宿主完成；控制类命令（Phase 2，ADR-0023）一律经宿主：CLI 进程自己永远只有只读策略。
//   没有桌面宿主时，控制类命令走向无头宿主，sim start 会把它拉起来。

public enum AICLI {
    public static let name = "msds-ai-cli"
    public static let version = "0.1.0"
    /// 直连 nt watch 不限时长时，等第一条数据最多等这么久。与宿主的 noDataLimitMs 是同一个数。
    public static let noDataLimitMs: Int64 = 5_000

    /// 一次调用的输入输出。environment 取环境变量；stdout / stderr 各收一行已经带换行的文本。
    public struct Context {
        public var arguments: [String]
        public var environment: (String) -> String?
        public var stdout: (String) -> Void
        public var stderr: (String) -> Void
        /// 自己这个可执行文件：sim start 拉起无头宿主（daemon）时用。nil = 进程自己所在的路径
        public var executablePath: String?
        /// 有没有收到停机请求（SIGINT / SIGTERM）。阻塞中的控制命令看到它就先失能再退出
        public var stopRequested: () -> Bool
        /// 启动自己的那个进程还在不在。它没了，使能中的命令同样先失能再退出
        public var callerGone: () -> Bool
        /// 可选：当前环境变量键集合（供 doctor 检查未登记的 AI 环境变量覆写）。默认 nil，不影响既有调用方
        public var environmentKeys: (() -> [String])?

        public init(arguments: [String], environment: @escaping (String) -> String?,
                    stdout: @escaping (String) -> Void, stderr: @escaping (String) -> Void) {
            self.arguments = arguments
            self.environment = environment
            self.stdout = stdout
            self.stderr = stderr
            executablePath = nil
            stopRequested = { AIStopFlag.isRaised }
            callerGone = { AICallerLiveness.callerHasExited() }
            environmentKeys = nil
        }
    }

    /// 跑一次命令，返回进程退出码。noDataLimitMs 让测试把「等第一条数据」的上限缩短；进程入口不传。
    public static func run(_ context: Context, noDataLimitMs limitMs: Int64 = AICLI.noDataLimitMs) -> Int32 {
        let noDataLimitMs = min(max(1, limitMs), 60_000)
        let out = Emitter(stdout: context.stdout, stderr: context.stderr)
        let invocation: Invocation
        switch parse(context.arguments) {
        case .success(let parsed): invocation = parsed
        // 用法跟着用法错误走；策略拒绝（点名了非回环目标）不是用法问题，不附用法
        case .failure(let failure): return out.fail(failure, data: failure.code == .deniedByPolicy ? nil : usage)
        }
        if invocation.flags.contains("help") { return out.succeed(usage) }
        if invocation.flags.contains("version") {
            return out.succeed(["name": .string(name), "version": .string(version),
                                "protocol": .int(AIIPC.protocolVersion),
                                // 这个工具经宿主能做到哪里：上限是 Sim-Only；CLI 进程自己永远只有只读策略
                                "ceiling": .string(AIHeadlessCeiling.name(for: AIIPC.controlCeiling))])
        }
        let words = invocation.positional
        // 命令表里没有的一律 METHOD_NOT_FOUND。解除急停、改策略，以及任何命令后面多出来的词，都落到这里。
        func unknown() -> Int32 {
            out.fail(Failure(code: .methodNotFound, message: "unknown_command"),
                     data: ["command": .string(words.prefix(3).joined(separator: " ")), "commands": commandNames])
        }
        switch words.first ?? "" {
        case "schema":
            return words.count == 1 ? commandSchema(invocation, context, out) : unknown()
        case "policy":
            return words.count == 1 ? commandPolicy(invocation, context, out) : unknown()
        case "status":
            return words.count == 1 ? commandStatus(invocation, context, out) : unknown()
        case "watch":
            return words.count == 1 ? commandStream(invocation, context, out, method: "watch") : unknown()
        case "nt":
            guard words.count >= 2 else { return unknown() }
            switch words[1] {
            case "list":
                return words.count == 2 ? commandNT(invocation, context, out, verb: "list", argument: "",
                                                    noDataLimitMs: noDataLimitMs) : unknown()
            case "get":
                return words.count == 3 ? commandNT(invocation, context, out, verb: "get", argument: words[2],
                                                    noDataLimitMs: noDataLimitMs) : unknown()
            case "watch":
                return words.count <= 3 ? commandNT(invocation, context, out, verb: "watch",
                                                    argument: words.count == 3 ? words[2] : "",
                                                    noDataLimitMs: noDataLimitMs) : unknown()
            case "set":
                // 缺词在这里报用法（INVALID_ARGUMENT），不是「没有这个命令」；多出来的词才归未知命令
                guard words.count <= 5 else { return unknown() }
                guard words.count == 5 else { return out.fail(Failure(code: .invalidArgument, message: "nt_set_usage"), data: usage) }
                return commandNTSet(words[2], words[3], words[4], invocation, context, out)
            default:
                return unknown()
            }
        case "sim" where words.count == 2 && words[1] == "start":
            return commandSimStart(invocation, context, out)
        case "sim" where words.count == 2 && words[1] == "stop":
            return commandControlCall("sim.stop", invocation, context, out)
        case "mode" where words.count >= 2 && words[1] == "set":
            // 缺模式名在这里报（INVALID_ARGUMENT），多出来的词归未知命令
            guard words.count == 3 else {
                return words.count < 3 ? out.fail(Failure(code: .invalidArgument, message: "mode_required"), data: usage) : unknown()
            }
            return commandModeSet(words[2], invocation, context, out)
        case "enable" where words.count == 1:
            return commandEnable(invocation, context, out)
        case "disable" where words.count == 1:
            return commandControlCall("disable", invocation, context, out)
        case "input" where words.count == 2 && words[1] == "set":
            return commandInputSet(invocation, context, out)
        case "input" where words.count == 2 && words[1] == "clear":
            return commandInputClear(invocation, context, out)
        case "practice" where words.count == 2 && words[1] == "start":
            return commandPracticeStart(invocation, context, out)
        case "practice" where words.count == 2 && words[1] == "stop":
            return commandControlCall("practice.stop", invocation, context, out)
        case "run-step" where words.count == 1:
            return commandRunStep(invocation, context, out)
        case "daemon" where words.count == 1:
            return commandDaemon(invocation, context, out)
        case "console" where words.count == 2 && words[1] == "tail":
            return commandConsole(invocation, context, out)
        case "logs" where words.count >= 2 && words[1] == "export":
            return commandLogs(invocation, context, out)
        case "doctor":
            return words.count == 1 ? commandDoctor(invocation, context, out) : unknown()
        case "audit" where words.count == 2 && words[1] == "verify":
            return commandAuditVerify(invocation, context, out)
        case "audit" where words.count == 2 && words[1] == "summary":
            return commandAuditSummary(invocation, context, out)
        case "":
            return out.fail(Failure(code: .invalidArgument, message: "missing_command"), data: usage)
        default:
            return unknown()
        }
    }

    // MARK: 命令

    private static func commandSchema(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        switch openHost(invocation, context) {
        case .success(let client):
            defer { client.close() }
            do {
                let result = try client.call("schema")
                var merged = result.objectValue ?? [:]
                merged["cliLocalCommands"] = localCommandSchemas
                return out.succeed(.object(merged))
            } catch let failure as AIIPCClient.Failure {
                return out.fail(hostFailure(failure))
            } catch {
                return out.fail(Failure(code: .internalError, message: "internal_error"))
            }
        case .failure(let failure):
            // 协议自描述是静态的：宿主没在跑也照样给，只是限额是无宿主时的说法
            guard failure.code == .unavailable else { return out.fail(failure) }
            var schema = AIIPC.schemaJSON(limits: headlessLimits).objectValue ?? [:]
            schema["host"] = false
            schema["cliLocalCommands"] = localCommandSchemas
            return out.succeed(.object(schema))
        }
    }

    private static func commandPolicy(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        switch openHost(invocation, context) {
        case .success(let client):
            defer { client.close() }
            return hostCall(client, "policy", out)
        case .failure(let failure):
            guard failure.code == .unavailable else { return out.fail(failure) }
            // 无宿主时本地只有一份固定的只读策略，没有任何开关能放宽它
            return out.succeed([
                "host": false,
                "mode": "headless",
                "configuredLevel": .string(AIPolicy.headlessReadOnly.level.rawValue),
                "ceiling": "read-only",
                "policy": AIPolicy.headlessReadOnly.json,
                "canReadRobotState": false,
                "note": "No desktop host is running. Without a host this CLI can describe itself, report this fixed read-only policy and export logs from this machine's log directory. It cannot read robot state.",
            ])
        }
    }

    /// status 不带流式参数时只取一帧快照（非流式的 status 方法）；带了 --count / --duration-ms / --interval-ms
    /// 就是一段有界的流，走宿主的 watch 方法，和 watch 命令同一条路。
    private static func commandStatus(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        let streaming = invocation.values["count"] != nil || invocation.values["duration-ms"] != nil
            || invocation.values["interval-ms"] != nil
        guard streaming else { return commandStream(invocation, context, out, method: "status") }
        // 只说了时长、没说帧数：帧数取上限，让时长来收尾。其余情况默认一帧
        let duration = invocation.values["duration-ms"].flatMap { Int64($0) } ?? 0
        let boundedByDuration = invocation.values["count"] == nil && duration > 0
        return commandStream(invocation, context, out, method: "watch", defaultCount: boundedByDuration ? 1000 : 1)
    }

    /// 一段流：每帧输出一行。status 默认一帧，watch 默认 10 帧；status 走流时由 commandStatus 给出默认帧数。
    private static func commandStream(_ invocation: Invocation, _ context: Context, _ out: Emitter,
                                      method: String, defaultCount: Int64? = nil) -> Int32 {
        let params: AIJSON
        do {
            params = try streamParameters(invocation, defaultCount: defaultCount ?? (method == "status" ? 1 : 10),
                                          maximumCount: 1000)
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        let client: AIIPCClient
        switch openHost(invocation, context) {
        case .success(let opened): client = opened
        case .failure(let failure): return out.fail(failure)
        }
        defer { client.close() }
        do {
            try client.stream(method, params: method == "status" ? [:] : params) { result, final in
                out.emit(["ok": true, "final": .bool(final), "result": result])
            }
            return 0
        } catch let failure as AIIPCClient.Failure {
            return out.fail(hostFailure(failure))
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
    }

    private static func commandNT(_ invocation: Invocation, _ context: Context, _ out: Emitter,
                                  verb: String, argument: String, noDataLimitMs: Int64) -> Int32 {
        let host = invocation.values["host"]
        let topic = argument
        if verb == "get", !AIPolicy.isValidTopicName(topic) {
            return out.fail(Failure(code: .invalidArgument, message: "invalid_topic"), data: usage)
        }
        if verb == "watch", topic.utf8.count > 256 {
            return out.fail(Failure(code: .invalidArgument, message: "invalid_prefix"), data: usage)
        }
        if let host {
            return directNT(invocation, context, out, host: host, topic: topic, verb: verb, noDataLimitMs: noDataLimitMs)
        }
        let client: AIIPCClient
        switch openHost(invocation, context) {
        case .success(let opened): client = opened
        case .failure(let failure): return out.fail(failure)
        }
        defer { client.close() }
        do {
            switch verb {
            case "list":
                return out.succeed(try client.call("nt.list"))
            case "get":
                return out.succeed(try client.call("nt.get", params: ["topic": .string(topic)]))
            default:
                let params = try streamParameters(invocation, defaultCount: 1000, maximumCount: 1000, defaultDurationMs: 5000)
                var merged = params.objectValue ?? [:]
                merged["prefix"] = .string(topic)
                try client.stream("nt.watch", params: .object(merged)) { result, final in
                    out.emit(["ok": true, "final": .bool(final), "result": result])
                }
                return 0
            }
        } catch let failure as AIIPCClient.Failure {
            return out.fail(hostFailure(failure))
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
    }

    private static func commandConsole(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        let lines: Int64
        do {
            lines = try invocation.integer("lines", default: 100, range: 1...1000)
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        let client: AIIPCClient
        switch openHost(invocation, context) {
        case .success(let opened): client = opened
        case .failure(let failure): return out.fail(failure)
        }
        defer { client.close() }
        return hostCall(client, "console.tail", params: ["lines": .int(lines)], out)
    }

    private static func commandLogs(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        let listing = invocation.flags.contains("list")
        let path = invocation.positional.count > 2 ? invocation.positional[2] : ""
        if invocation.positional.count > 3 {
            return out.fail(Failure(code: .invalidArgument, message: "too_many_arguments"), data: usage)
        }
        if listing {
            if !path.isEmpty {
                return out.fail(Failure(code: .invalidArgument, message: "logs_export_list_takes_no_path"), data: usage)
            }
        } else if path.isEmpty {
            return out.fail(Failure(code: .invalidArgument, message: "logs_export_requires_a_path"), data: usage)
        }
        let result: AIJSON
        switch openHost(invocation, context) {
        case .success(let client):
            defer { client.close() }
            do {
                result = listing ? try client.call("logs.list") : try client.call("logs.export", params: ["path": .string(path)])
            } catch let failure as AIIPCClient.Failure {
                return out.fail(hostFailure(failure))
            } catch {
                return out.fail(Failure(code: .internalError, message: "internal_error"))
            }
        case .failure(let failure):
            // 令牌不对、协议不符这类错误不能悄悄降级成读本地目录；只有宿主没在跑才自己读
            guard failure.code == .unavailable, failure.message == "desktop_host_not_running" else {
                return out.fail(failure)
            }
            if listing {
                guard let root = AILogExport.defaultLogRoot(environment: context.environment) else {
                    return out.fail(Failure(code: .unavailable, message: "log_directory_not_found"))
                }
                result = AILogExport.listing(in: root)
            } else {
                guard let root = AILogExport.defaultLogRoot(environment: context.environment) else {
                    return out.fail(Failure(code: .unavailable, message: "log_directory_not_found"))
                }
                let outcome = AILogExport.export(path: path, within: root)
                guard outcome.ok else {
                    return out.fail(Failure(code: outcome.errorCode ?? .internalError, message: outcome.reason),
                                    data: outcome.detail)
                }
                result = outcome.json
            }
        }
        if let destination = invocation.values["out"] {
            return writeFile(destination, result, out)
        }
        return out.succeed(result)
    }

    /// --out：把结果写进一个还不存在的文件。已有的东西一律不覆盖，符号链接也不跟。
    private static func writeFile(_ destination: String, _ result: AIJSON, _ out: Emitter) -> Int32 {
        guard !destination.isEmpty, destination.utf8.count <= 4096 else {
            return out.fail(Failure(code: .invalidArgument, message: "invalid_output_path"))
        }
        let url = URL(fileURLWithPath: destination)
        let parent = url.deletingLastPathComponent()
        guard AISafePath.isDirectory(parent) else {
            return out.fail(Failure(code: .ioError, message: "output_directory_missing"))
        }
        // 悬空的符号链接在 FileManager 眼里「不存在」，直接建文件会跟到链接目标：先按链接本身查
        guard !AISafePath.isSymbolicLink(url) else {
            return out.fail(Failure(code: .ioError, message: "output_path_is_symbolic_link"))
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            return out.fail(Failure(code: .ioError, message: "output_file_exists"))
        }
        let data = AIJSON.encodeLine(result)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]),
              AISafePath.isRegularFile(url) else {
            return out.fail(Failure(code: .ioError, message: "cannot_write_output_file"))
        }
        return out.succeed(["exportedTo": .string(url.path), "byteCount": .int(Int64(data.count))])
    }

    // MARK: 直连 NT4（--host / --port）

    /// 不经宿主，直接连机器人或仿真器上的 NT4 服务端。只认回环目标，策略是无宿主的固定只读策略。
    private static func directNT(_ invocation: Invocation, _ context: Context, _ out: Emitter,
                                 host: String, topic: String, verb: String, noDataLimitMs: Int64) -> Int32 {
        let port: UInt16
        let timeoutMs: Int64
        let count: Int64
        let durationMs: Int64
        do {
            let portValue = try invocation.integer("port", default: Int64(NT4Client.defaultPort), range: 1...65_535)
            port = UInt16(portValue)
            timeoutMs = try invocation.integer("timeout-ms", default: 1500, range: 100...30_000)
            let stream = try streamParameters(invocation, defaultCount: 1000, maximumCount: 1000, defaultDurationMs: 5000)
            count = stream["count"].intValue ?? 1000
            durationMs = stream["durationMs"].intValue ?? 5000
        } catch let failure as Failure {
            return out.fail(failure)
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        var options = NT4Client.Options()
        options.connectTimeout = Double(timeoutMs) / 1000
        options.handshakeTimeout = Double(timeoutMs) / 1000
        options.subscribeOnConnect = [topic]
        let client = NT4Client(options: options)
        do {
            try client.connect(host: host, port: port, policy: AIPolicy.headlessReadOnly)
        } catch let failure as NT4Client.Failure {
            return out.fail(ntFailure(failure))
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
        defer { client.disconnect() }

        switch verb {
        case "list":
            pause(milliseconds: timeoutMs)
            guard client.isConnected, let target = client.currentTarget else {
                return out.fail(clientFailure(client))
            }
            return out.succeed([
                "mode": "direct",
                "connected": true,
                "target": target.json,
                "topics": .array(client.listTopics().map { $0.json }),
            ])
        case "get":
            let deadline = DispatchTime.now() + DispatchTimeInterval.milliseconds(Int(timeoutMs))
            while client.get(topic: topic) == nil, DispatchTime.now() < deadline, client.isConnected {
                _ = client.waitForSamples(timeout: 0.05)
            }
            guard client.isConnected else { return out.fail(clientFailure(client)) }
            guard let sample = client.get(topic: topic) else {
                return out.fail(Failure(code: .notFound, message: "no_value_for_topic"))
            }
            return out.succeed(["mode": "direct", "sample": sample.json])
        default:
            return directWatch(client, topic: topic, count: count, durationMs: durationMs, noDataLimitMs: noDataLimitMs,
                               out: out)
        }
    }

    private static func directWatch(_ client: NT4Client, topic: String, count: Int64, durationMs: Int64,
                                    noDataLimitMs: Int64, out: Emitter) -> Int32 {
        let started = DispatchTime.now().uptimeNanoseconds
        var emitted: Int64 = 0
        while client.isConnected {
            let elapsedMs = Int64((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            // 不限时长时这个上限只管「等第一条数据」，与宿主一致：到了上限还没有数据就收尾退出；
            // 有了数据就一直数到帧数为止，不会在上限处被截断
            let expired = durationMs == 0 ? (emitted == 0 && elapsedMs >= noDataLimitMs) : elapsedMs >= durationMs
            let batch = client.drainSamples().filter { sample in
                guard let name = sample.topicName else { return false }
                return topic.isEmpty || name.hasPrefix(topic)
            }
            if !batch.isEmpty {
                emitted += 1
                let final = emitted >= count || expired
                out.emit(["ok": true, "final": .bool(final), "result": [
                    "seq": .int(emitted),
                    "samples": .array(batch.map { $0.json }),
                    "dropped": 0,
                ]])
                if final { return 0 }
            } else if expired {
                out.emit(["ok": true, "final": true, "result": ["seq": .int(emitted), "samples": [], "empty": true]])
                return 0
            }
            _ = client.waitForSamples(timeout: 0.1)
        }
        return out.fail(clientFailure(client))
    }

    private static func clientFailure(_ client: NT4Client) -> Failure {
        if let failure = client.lastFailure { return ntFailure(failure) }
        return Failure(code: .notConnected, message: "nt4_not_connected")
    }

    private static func ntFailure(_ failure: NT4Client.Failure) -> Failure {
        switch failure {
        case .denied(let denial): return Failure(code: denial.code, message: denial.reason)
        case .invalidArgument(let reason): return Failure(code: .invalidArgument, message: reason)
        case .timeout(let reason): return Failure(code: .timeout, message: reason)
        case .transport(let reason): return Failure(code: .notConnected, message: reason)
        case .protocolError(let reason): return Failure(code: .protocolMismatch, message: reason)
        case .frameTooLarge(let length): return Failure(code: .protocolMismatch, message: "frame_too_large_\(length)")
        case .notConnected: return Failure(code: .notConnected, message: "nt4_not_connected")
        case .alreadyConnected: return Failure(code: .internalError, message: "already_connected")
        case .systemRandomUnavailable: return Failure(code: .internalError, message: "system_random_unavailable")
        }
    }

    // MARK: 宿主连接

    static func openHost(_ invocation: Invocation, _ context: Context, control: Bool = false) -> Result<AIIPCClient, Failure> {
        if let address = invocation.values["endpoint"] {
            let named = AILocalEndpoint(address: address)
            // 指名的就是无头端点时，令牌文件也按无头的名字找；别的端点仍用它旁边的那一个
            let tokenFile = invocation.values["token-file"]
                ?? (named == AILocalEndpoint.headless(environment: context.environment)
                    ? named.headlessTokenFilePath(environment: context.environment) : nil)
            return connectHost(named, tokenFile: tokenFile, context)
        }
        let tokenFile = invocation.values["token-file"]
        if control {
            // 控制类命令只认无头宿主（桌面宿主在 Phase 2 没有控制后端）
            return connectHeadless(tokenFile: tokenFile, context)
        }
        // 读命令：桌面宿主在就问它，不在再问无头宿主
        switch connectHost(.default(environment: context.environment), tokenFile: tokenFile, context) {
        case .failure(let failure) where failure.message == "desktop_host_not_running":
            return connectHeadless(tokenFile: tokenFile, context)
        case let other:
            return other
        }
    }

    private static func connectHeadless(tokenFile: String?, _ context: Context) -> Result<AIIPCClient, Failure> {
        let headless = AILocalEndpoint.headless(environment: context.environment)
        return connectHost(headless, tokenFile: tokenFile ?? headless.headlessTokenFilePath(environment: context.environment),
                           context)
    }

    private static func connectHost(_ endpoint: AILocalEndpoint, tokenFile: String?, _ context: Context) -> Result<AIIPCClient, Failure> {
        var options = AIIPCClient.Options()
        options.tokenFilePath = tokenFile
        options.connectTimeoutMs = 1000
        let client = AIIPCClient(endpoint: endpoint, options: options)
        do {
            try client.connect()
            return .success(client)
        } catch let failure as AIIPCClient.Failure {
            return .failure(hostFailure(failure))
        } catch {
            return .failure(Failure(code: .internalError, message: "internal_error"))
        }
    }

    static func hostCall(_ client: AIIPCClient, _ method: String, params: AIJSON = [:], _ out: Emitter) -> Int32 {
        do {
            return out.succeed(try client.call(method, params: params))
        } catch let failure as AIIPCClient.Failure {
            return out.fail(hostFailure(failure))
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
    }

    static func hostFailure(_ failure: AIIPCClient.Failure) -> Failure {
        switch failure {
        case .invalidEndpoint(let defect):
            return Failure(code: .invalidArgument, message: "invalid_endpoint", detail: endpointDetail(defect))
        case .transport(.invalidEndpoint(let defect)):
            return Failure(code: .invalidArgument, message: "invalid_endpoint", detail: defect.description)
        case .transport(.hostNotRunning):
            return Failure(code: .unavailable, message: "desktop_host_not_running")
        case .transport(.refused):
            return Failure(code: .unavailable, message: "desktop_host_refused_connection")
        case .transport(.timedOut):
            return Failure(code: .timeout, message: "desktop_host_connect_timeout")
        case .transport(.endpointUntrusted(let reason)):
            return Failure(code: .unauthorized, message: "endpoint_untrusted", detail: reason)
        case .transport(.peerMismatch):
            return Failure(code: .unauthorized, message: "endpoint_peer_mismatch")
        case .transport(.system(let reason)):
            return Failure(code: .unavailable, message: "desktop_host_transport_error", detail: reason)
        case .token(let reason):
            return Failure(code: .unauthorized, message: "session_token_unavailable", detail: tokenDetail(reason))
        case .protocolError(let reason):
            return Failure(code: .protocolMismatch, message: reason)
        case .protocolMismatch(let supported, let offered):
            let offeredText = offered.map { String($0) } ?? "none"
            return Failure(code: .protocolMismatch, message: "protocol_version_mismatch",
                           detail: "host supports \(supported), client offered \(offeredText)")
        case .unauthorized:
            return Failure(code: .unauthorized, message: "session_token_rejected")
        case .denied(let denial):
            return Failure(code: denial.code, message: denial.reason, data: denial.data)
        case .host(let denial):
            return Failure(code: denial.code, message: denial.reason, data: denial.data)
        case .timeout(let label):
            return Failure(code: .timeout, message: "host_response_timeout", detail: label)
        case .notConnected:
            return Failure(code: .unavailable, message: "desktop_host_connection_closed")
        }
    }

    /// CLI 的对外文本一律英文：这两处失败原因在库里带中文说明，这里换成机器可读的短标识。
    private static func endpointDetail(_ defect: AILocalEndpoint.Defect) -> String {
        switch defect {
        case .empty: return "empty"
        case .relativePath: return "relative_path"
        case .tooLong(let limit): return "too_long_limit_\(limit)"
        case .containsNUL: return "contains_nul"
        case .notAPipeName: return "not_a_pipe_name"
        case .dottedPathComponent: return "dotted_path_component"
        }
    }

    private static func tokenDetail(_ failure: AITokenFile.Failure) -> String {
        switch failure {
        case .directoryUntrusted(let detail): return "directory_\(detail)"
        case .existingFileUntrusted(let detail): return "existing_file_\(detail)"
        case .cannotWrite(let detail): return "cannot_write_\(detail)"
        case .cannotRead(let detail): return "cannot_read_\(detail)"
        case .untrusted(let detail): return detail
        }
    }

    // MARK: 参数

    struct Failure: Error {
        let code: AIErrorCode
        let message: String
        var detail: String? = nil
        /// 随错误一起输出到 stdout 的结构化附加数据（与错误码同一个对象里）
        var data: AIJSON? = nil
    }

    struct Invocation {
        var positional: [String] = []
        var values: [String: String] = [:]
        /// 可以写多次的选项（run-step 的 --set / --sample）：按出现的顺序收着
        var lists: [String: [String]] = [:]
        var flags: Set<String> = []

        func integer(_ key: String, default fallback: Int64, range: ClosedRange<Int64>) throws -> Int64 {
            guard let text = values[key] else { return fallback }
            guard let value = Int64(text), range.contains(value) else {
                throw Failure(code: .invalidArgument, message: "invalid_" + key.replacingOccurrences(of: "-", with: "_"))
            }
            return value
        }
    }

    static let commandNames: AIJSON = .array([
        "schema", "policy", "status", "watch", "nt list", "nt get <topic>", "nt watch [prefix]", "console tail", "logs export <path>",
        "doctor", "audit verify", "audit summary",
        "sim start", "sim stop", "mode set <mode>", "enable", "disable", "input set", "input clear",
        "nt set <topic> <type> <value>", "practice start", "practice stop", "run-step",
    ].map(AIJSON.string))
    static let globalOptions = ["endpoint", "token-file", "host", "port", "nt-port", "timeout-ms"]
    static let globalFlags: Set<String> = ["help", "version"]
    static let commandFlags: [String: Set<String>] = [
        "logs": ["list"],
        "doctor": ["json", "require-host"],
        "audit": ["json", "bench-4a"],
    ]
    static let flagOptions = Array(globalFlags.union(commandFlags.values.flatMap { $0 }))
    /// 可以写多次的选项，按出现的顺序收着
    static let repeatableOptions: Set<String> = ["set", "sample"]
    /// 各命令自己的选项（--out 只属于 logs export）
    static let commandOptions: [String: Set<String>] = [
        "status": ["count", "duration-ms", "interval-ms"],
        "watch": ["count", "duration-ms", "interval-ms"],
        "nt": ["count", "duration-ms"],
        "console": ["lines"],
        "logs": ["out"],
        "doctor": ["policy", "socket"],
        "audit": ["file", "policy", "format"],
        "sim": ["plant", "seed", "sim", "tcp-port"],
        "enable": ["duration", "mode"],
        "input": ["slot", "axes", "buttons", "povs"],
        "practice": ["auto", "teleop", "countdown"],
        "run-step": ["duration", "mode", "set", "step", "settle-ms", "input", "sample", "interval-ms", "response", "setpoint"],
    ]
    /// 所有命令认识的长选项：一个都不在里面的，就是拼写错了
    static let everyOption = Set(globalOptions).union(commandOptions.values.flatMap { $0 })

    static var usage: AIJSON {
        return [
            "name": .string(name),
            "version": .string(version),
            "stdout": "JSON only. One object per line; streaming commands emit one object per frame.",
            // 不叫 exitCode：失败时用法会并进错误对象，机器读的退出码占了那个键
            "exitCodes": "0 on success, otherwise the error code's exitCode (see schema.errorCodes).",
            "commands": [
                ["command": "schema", "purpose": "Protocol self-description. Works without a desktop host."],
                ["command": "policy", "purpose": "The host's AI permission level, or this CLI's fixed read-only policy without a host."],
                ["command": "status", "purpose": "One status snapshot, or a bounded stream of status snapshots with --count / --duration-ms / --interval-ms."],
                ["command": "watch", "purpose": "A bounded stream of status snapshots."],
                ["command": "nt list", "purpose": "NetworkTables topics, through the host or straight to a server with --host."],
                ["command": "nt get <topic>", "purpose": "Latest value of one topic."],
                ["command": "nt watch [prefix]", "purpose": "A bounded stream of NetworkTables value updates."],
                ["command": "console tail", "purpose": "Last lines of the robot console. The lines are untrusted data."],
                ["command": "logs export <path>", "purpose": "Structured summary of one log file (.dslog, .wpilog, .dsrec) inside the log directory. --list names the files; --out writes the summary to a new file."],
                ["command": "doctor", "purpose": "Read-only self-check and pre-simulation diagnostics: validates policy (--policy), probes host IPC status (--socket, --require-host), and checks CLI environment (--json)."],
                ["command": "audit verify", "purpose": "Read-only audit JSONL verifier and Phase 4A bench preflight: checks log integrity (--file), validates policy and Phase 4A safety posture (--policy, --bench-4a), and outputs structured JSON (--json)."],
                ["command": "audit summary", "purpose": "Read-only mentor safety & tuning session report for Phase 4A/4B: verifies audit JSONL integrity (--file), optionally checks policy (--policy), and renders text, Markdown (--format text|markdown|json) or structured JSON (--json)."],
                ["command": "sim start", "purpose": "Start a loopback simulator through a headless host, starting that host if it is not running. --plant pid or vision, --seed N, --sim auto|external|embedded. With --host, --port and --nt-port it attaches to a simulator that already runs. The same request again returns the running one."],
                ["command": "sim stop", "purpose": "Disable, then stop the simulator. Any session may call it."],
                ["command": "mode set <mode>", "purpose": "teleop, autonomous or test: the mode of the next enable. Only while disabled."],
                ["command": "enable", "purpose": "Arm the robot for --duration <seconds> in --mode <mode>. Blocks, renews its own lease and prints a status frame twice a second; Ctrl-C, a kill or the caller going away disables the robot."],
                ["command": "disable", "purpose": "Disable now and end the active lease. Any session may call it."],
                ["command": "input set", "purpose": "One virtual joystick slot: --slot N, --axes 0.5,-0.2, --buttons 1,3, --povs 90,-1. Axes are clamped by the host and return to neutral after 0.5 s."],
                ["command": "input clear", "purpose": "Return virtual joystick input to neutral. --slot N clears only one slot."],
                ["command": "nt set <topic> <type> <value>", "purpose": "Write one NetworkTables value with an explicit type: boolean, double, int, float, string, raw (base64) or an array such as double[]. Arrays are comma separated."],
                ["command": "practice start", "purpose": "Run a practice sequence and block until it ends: --countdown, --auto and --teleop seconds. Needs practice in the mode allowlist."],
                ["command": "practice stop", "purpose": "Abort the practice sequence and disable."],
                ["command": "run-step", "purpose": "One bounded experiment at 50 Hz in the host: --duration <seconds>, --set /topic=type:value presets, --step /topic=type:value written when the robot is enabled, --input axes=0.3,buttons=2, --sample /topic (repeatable), --interval-ms, --settle-ms, --response and --setpoint for the step-response metrics. It always ends disabled and prints the series and metrics in the last frame."],
            ],
            "globalOptions": [
                ["name": "--endpoint", "meaning": "Local IPC endpoint of the host (socket path or pipe name). Given, nothing else is tried."],
                ["name": "--token-file", "meaning": "Where to read the session token. Default: next to the endpoint."],
                ["name": "--host", "meaning": "A loopback target: the NetworkTables server for nt list, nt get and nt watch, or the simulator to attach to for sim start. Any other address is DENIED_BY_POLICY non_loopback_target."],
                ["name": "--port", "meaning": "NetworkTables port for --host (default 5810), or the control port of the simulator for sim start."],
                ["name": "--nt-port", "meaning": "The simulator's NetworkTables port for sim start."],
                ["name": "--timeout-ms", "meaning": "Connect / first-value timeout for --host. Default 1500."],
            ],
            "notAvailable": "There is no command to reset the e-stop or to change the AI policy. Control commands go through a host, and only ever toward a loopback simulator.",
        ]
    }

    static let localCommandSchemas: AIJSON = .array([
        [
            "command": "doctor",
            "readOnly": true,
            "options": ["--policy", "--socket", "--endpoint", "--token-file", "--timeout-ms"],
            "flags": ["--json", "--require-host"],
            "summary": "Read-only self-check for policy posture, host IPC status, and CLI environment.",
        ],
        [
            "command": "audit verify",
            "readOnly": true,
            "options": ["--file", "--policy"],
            "flags": ["--json", "--bench-4a"],
            "summary": "Read-only audit JSONL integrity verifier and Phase 4A bench preflight.",
        ],
        [
            "command": "audit summary",
            "readOnly": true,
            "options": ["--file", "--policy", "--format"],
            "flags": ["--json"],
            "formats": ["text", "markdown", "json"],
            "defaultFormat": "text",
            "summary": "Read-only mentor safety and Phase 4A/4B tuning session summary from an audit JSONL file.",
        ],
    ])

    static var headlessLimits: AIJSON {
        return [
            "maximumWatchFrames": .int(1000),
            "maximumWatchDurationMs": .int(60_000),
            "maximumConsoleLines": .int(1000),
        ]
    }

    static func parse(_ arguments: [String]) -> Result<Invocation, Failure> {
        var invocation = Invocation()
        var index = 0
        var positionalOnly = false
        while index < arguments.count {
            let token = arguments[index]
            index += 1
            if positionalOnly || !token.hasPrefix("--") {
                guard token.utf8.count <= 4096 else { return .failure(Failure(code: .invalidArgument, message: "argument_too_long")) }
                invocation.positional.append(token)
                continue
            }
            if token == "--" {
                positionalOnly = true
                continue
            }
            let body = String(token.dropFirst(2))
            let pieces = body.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let name = pieces[0]
            var value: String? = pieces.count == 2 ? pieces[1] : nil
            if value == nil, flagOptions.contains(name) {
                invocation.flags.insert(name)
                continue
            }
            if value == nil {
                // 哪条命令都不认识的选项直接说不认识，不去猜它要不要带值
                guard everyOption.contains(name) else {
                    return .failure(Failure(code: .invalidArgument, message: "unknown_option_--\(name)"))
                }
                guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                    return .failure(Failure(code: .invalidArgument, message: "option_--\(name)_needs_a_value"))
                }
                value = arguments[index]
                index += 1
            }
            guard let taken = value, taken.utf8.count <= 4096, name.utf8.count <= 32 else {
                return .failure(Failure(code: .invalidArgument, message: "invalid_option_--\(name)"))
            }
            if repeatableOptions.contains(name) {
                invocation.lists[name, default: []].append(taken)
            } else {
                if invocation.values[name] != nil { return .failure(Failure(code: .invalidArgument, message: "option_--\(name)_repeated")) }
                invocation.values[name] = taken
            }
        }
        // 选项与标志必须属于这条命令
        let command = invocation.positional.first ?? ""
        let allowed = Set(globalOptions).union(commandOptions[command] ?? [])
        let supplied = Set(invocation.values.keys).union(invocation.lists.keys)
        for name in supplied.sorted() where !allowed.contains(name) {
            return .failure(Failure(code: .invalidArgument, message: "unknown_option_--\(name)"))
        }
        let allowedFlags = globalFlags.union(commandFlags[command] ?? [])
        for name in invocation.flags.sorted() where !allowedFlags.contains(name) {
            return .failure(Failure(code: .invalidArgument, message: "unknown_option_--\(name)"))
        }
        // audit 子命令各自的专属选项边界（audit verify 不认 --format，audit summary 不认 --bench-4a）
        if command == "audit", invocation.positional.count >= 2 {
            let subcommand = invocation.positional[1]
            if subcommand == "verify", supplied.contains("format") {
                return .failure(Failure(code: .invalidArgument, message: "unknown_option_--format"))
            }
            if subcommand == "summary", invocation.flags.contains("bench-4a") {
                return .failure(Failure(code: .invalidArgument, message: "unknown_option_--bench-4a"))
            }
        }
        if let host = invocation.values["host"], host.isEmpty {
            return .failure(Failure(code: .invalidArgument, message: "option_--host_is_empty"))
        }
        // 控制类命令点名了非回环主机：解析期就按策略拒，先于其他任何检查。
        // nt list / get / watch 的直连读保持原样（原因标识由 NT4Client 给）
        if let host = invocation.values["host"], !isDirectNTRead(invocation.positional), !AIPolicy.isLoopbackHost(host) {
            return .failure(Failure(code: .deniedByPolicy, message: "non_loopback_target"))
        }
        // nt set 永远经宿主写：CLI 自己不直连任何服务器去写
        if isDirectNTWrite(invocation.positional),
           invocation.values["host"] != nil || invocation.values["port"] != nil || invocation.values["nt-port"] != nil {
            return .failure(Failure(code: .invalidArgument, message: "direct_write_not_supported"))
        }
        return .success(invocation)
    }

    private static func isDirectNTRead(_ words: [String]) -> Bool {
        words.count >= 2 && words[0] == "nt" && ["list", "get", "watch"].contains(words[1])
    }

    private static func isDirectNTWrite(_ words: [String]) -> Bool {
        words.count >= 2 && words[0] == "nt" && words[1] == "set"
    }

    /// 流式命令的公共参数。status 默认一帧；watch 默认 10 帧。
    private static func streamParameters(_ invocation: Invocation, defaultCount: Int64, maximumCount: Int64,
                                         defaultDurationMs: Int64 = 0) throws -> AIJSON {
        let count = try invocation.integer("count", default: defaultCount, range: 1...maximumCount)
        let duration = try invocation.integer("duration-ms", default: defaultDurationMs, range: 0...60_000)
        var params: [String: AIJSON] = ["count": .int(count), "durationMs": .int(duration)]
        if invocation.values["interval-ms"] != nil {
            params["intervalMs"] = .int(try invocation.integer("interval-ms", default: 250, range: 100...5000))
        }
        return .object(params)
    }

    static func pause(milliseconds: Int64) {
        Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
    }

    struct Emitter {
        let stdout: (String) -> Void
        let stderr: (String) -> Void

        func emit(_ json: AIJSON) {
            stdout(String(decoding: AIJSON.encodeLine(json), as: UTF8.self))
        }

        func succeed(_ result: AIJSON) -> Int32 {
            emit(["ok": true, "result": result])
            return 0
        }

        func fail(_ failure: Failure, data: AIJSON? = nil) -> Int32 {
            var line = "\(AICLI.name): \(failure.code.rawValue): \(failure.message)"
            if let detail = failure.detail { line += " (\(detail))" }
            stderr(line)
            var error: [String: AIJSON] = ["code": .string(failure.code.rawValue), "message": .string(failure.message),
                                           "summary": .string(failure.code.summary)]
            if let detail = failure.detail { error["detail"] = .string(detail) }
            var object: [String: AIJSON] = [:]
            if let attached = data ?? failure.data, case .object(let fields) = attached {
                for (key, value) in fields { object[key] = value }
            }
            // ok / error / exitCode 是机器读的，附加数据（比如用法里的同名说明）盖不掉它们
            object["ok"] = .bool(false)
            object["error"] = .object(error)
            object["exitCode"] = .int(Int64(failure.code.exitCode))
            emit(.object(object))
            return failure.code.exitCode
        }
    }
}
