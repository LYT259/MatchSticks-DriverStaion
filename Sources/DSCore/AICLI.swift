import Foundation

// MARK: - AI 专用 CLI 的命令引擎（AI CLI Phase 1，ADR-0022）
//
// 引擎放在 DSCore 里，测试可以进程内调用；可执行 target 的 main.swift 只负责进程的进出。
//
// 约定：
// - stdout 只输出 JSON：一次性命令一行，流式命令每帧一行（NDJSON）。出错也是一行 JSON，带稳定的错误码。
// - stderr 只输出诊断文本。没有颜色，没有交互提示。
// - 退出码取自错误码：0 成功，其余见 schema 的 errorCodes。
// - 只有只读命令。使能、切模式、虚拟手柄、NT4 写入在这里没有入口：命令表里没有，解析器也不认别名。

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

        public init(arguments: [String], environment: @escaping (String) -> String?,
                    stdout: @escaping (String) -> Void, stderr: @escaping (String) -> Void) {
            self.arguments = arguments
            self.environment = environment
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    /// 跑一次命令，返回进程退出码。noDataLimitMs 让测试把「等第一条数据」的上限缩短；进程入口不传。
    public static func run(_ context: Context, noDataLimitMs limitMs: Int64 = AICLI.noDataLimitMs) -> Int32 {
        let noDataLimitMs = min(max(1, limitMs), 60_000)
        let out = Emitter(stdout: context.stdout, stderr: context.stderr)
        let invocation: Invocation
        switch parse(context.arguments) {
        case .success(let parsed): invocation = parsed
        case .failure(let failure): return out.fail(failure, data: usage)
        }
        if invocation.flags.contains("help") { return out.succeed(usage) }
        if invocation.flags.contains("version") {
            return out.succeed(["name": .string(name), "version": .string(version),
                                "protocol": .int(AIIPC.protocolVersion), "ceiling": "read-only"])
        }
        let words = invocation.positional
        // 命令表里没有的一律 METHOD_NOT_FOUND。使能、切模式、写值、解除急停、改策略，以及只读命令后面多出来的词，都落到这里。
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
            default:
                return unknown()
            }
        case "console" where words.count == 2 && words[1] == "tail":
            return commandConsole(invocation, context, out)
        case "logs" where words.count >= 2 && words[1] == "export":
            return commandLogs(invocation, context, out)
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
            return hostCall(client, "schema", out)
        case .failure(let failure):
            // 协议自描述是静态的：宿主没在跑也照样给，只是限额是无宿主时的说法
            guard failure.code == .unavailable else { return out.fail(failure) }
            var schema = AIIPC.schemaJSON(limits: headlessLimits).objectValue ?? [:]
            schema["host"] = false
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
            try client.stream(method, params: params) { result, final in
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

    private static func openHost(_ invocation: Invocation, _ context: Context) -> Result<AIIPCClient, Failure> {
        let endpoint: AILocalEndpoint
        if let address = invocation.values["endpoint"] {
            endpoint = AILocalEndpoint(address: address)
        } else {
            endpoint = AILocalEndpoint.default(environment: context.environment)
        }
        var options = AIIPCClient.Options()
        options.tokenFilePath = invocation.values["token-file"]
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

    private static func hostCall(_ client: AIIPCClient, _ method: String, params: AIJSON = [:], _ out: Emitter) -> Int32 {
        do {
            return out.succeed(try client.call(method, params: params))
        } catch let failure as AIIPCClient.Failure {
            return out.fail(hostFailure(failure))
        } catch {
            return out.fail(Failure(code: .internalError, message: "internal_error"))
        }
    }

    private static func hostFailure(_ failure: AIIPCClient.Failure) -> Failure {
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

    private struct Failure: Error {
        let code: AIErrorCode
        let message: String
        var detail: String? = nil
        /// 随错误一起输出到 stdout 的结构化附加数据（与错误码同一个对象里）
        var data: AIJSON? = nil
    }

    private struct Invocation {
        var positional: [String] = []
        var values: [String: String] = [:]
        var flags: Set<String> = []

        func integer(_ key: String, default fallback: Int64, range: ClosedRange<Int64>) throws -> Int64 {
            guard let text = values[key] else { return fallback }
            guard let value = Int64(text), range.contains(value) else {
                throw Failure(code: .invalidArgument, message: "invalid_" + key.replacingOccurrences(of: "-", with: "_"))
            }
            return value
        }
    }

    private static let commandNames: AIJSON = .array(["schema", "policy", "status", "watch", "nt list", "nt get <topic>",
                                                      "nt watch [prefix]", "console tail", "logs export <path>"].map(AIJSON.string))
    private static let globalOptions = ["endpoint", "token-file", "host", "port", "timeout-ms"]
    private static let flagOptions = ["help", "version", "list"]
    /// 各命令自己的选项（--out 只属于 logs export）
    private static let commandOptions: [String: Set<String>] = [
        "status": ["count", "duration-ms", "interval-ms"],
        "watch": ["count", "duration-ms", "interval-ms"],
        "nt": ["count", "duration-ms"],
        "console": ["lines"],
        "logs": ["out"],
    ]
    /// 所有命令认识的长选项：一个都不在里面的，就是拼写错了
    private static let everyOption = Set(globalOptions).union(commandOptions.values.flatMap { $0 })

    private static var usage: AIJSON {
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
            ],
            "globalOptions": [
                ["name": "--endpoint", "meaning": "Local IPC endpoint of the desktop host (socket path or pipe name)."],
                ["name": "--token-file", "meaning": "Where to read the session token. Default: next to the endpoint."],
                ["name": "--host", "meaning": "Connect straight to a NetworkTables server instead of the host. IPv4 literal or localhost; loopback only."],
                ["name": "--port", "meaning": "NetworkTables port for --host. Default 5810."],
                ["name": "--timeout-ms", "meaning": "Connect / first-value timeout for --host. Default 1500."],
            ],
            "notAvailable": "There is no command to enable the robot, change mode, inject joystick input, write NetworkTables, reset the e-stop or change the AI policy.",
        ]
    }

    private static var headlessLimits: AIJSON {
        return [
            "maximumWatchFrames": .int(1000),
            "maximumWatchDurationMs": .int(60_000),
            "maximumConsoleLines": .int(1000),
        ]
    }

    private static func parse(_ arguments: [String]) -> Result<Invocation, Failure> {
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
            if invocation.values[name] != nil { return .failure(Failure(code: .invalidArgument, message: "option_--\(name)_repeated")) }
            invocation.values[name] = taken
        }
        // 选项必须属于这条命令
        let command = invocation.positional.first ?? ""
        let allowed = Set(globalOptions).union(commandOptions[command] ?? [])
        for name in invocation.values.keys where !allowed.contains(name) {
            return .failure(Failure(code: .invalidArgument, message: "unknown_option_--\(name)"))
        }
        if let host = invocation.values["host"], host.isEmpty {
            return .failure(Failure(code: .invalidArgument, message: "option_--host_is_empty"))
        }
        return .success(invocation)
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

    private static func pause(milliseconds: Int64) {
        Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
    }

    private struct Emitter {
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
