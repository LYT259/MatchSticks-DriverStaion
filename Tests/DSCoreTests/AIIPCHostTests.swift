import Foundation
import DSCore

// MARK: - AI IPC 宿主（ADR-0022）
//
// 在真实的本机字节流上跑完整的握手、方法、限速与滥用帧。每个用例有自己的端点、令牌与临时目录。
// 宿主不监听网卡、不占 TCP / UDP 端口；NT4 服务端是被测对象，绑的是回环地址上的临时端口。

func aiRunIPCHostTests() {
    runTest("aiIPCHostHandshake", aiIPCHostHandshakeTests)
    runTest("aiIPCHostMethods", aiIPCHostMethodsTests)
    runTest("aiIPCHostAbuse", aiIPCHostAbuseTests)
    runTest("aiIPCHostCloseGrace", aiIPCHostCloseGraceTests)
    runTest("aiIPCHostNT4AndLogs", aiIPCHostNT4AndLogsTests)
    runTest("aiIPCHostPolicyCut", aiIPCHostPolicyCutTests)
    runTest("aiIPCHostIdleCountdown", aiIPCHostIdleCountdownTests)
}

/// 轮询等待一个条件成立（宿主的会话线程是异步的）。
func aiWaitFor(timeoutMs: Int = 3000, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
    while !condition(), Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

/// 宿主断开之后，这一端读到的就是连接没了。.closed 是对端有序关闭。Linux 上宿主带着没读走的数据关套接字时，
/// 内核给对端的是 ECONNRESET，读到的就是 .failed。两种都是断开，客户端对它们的处理也一样。
private func aiDisconnected(_ outcome: AILineFramer.Outcome) -> Bool {
    outcome == .closed || outcome == .failed
}

/// 等「宿主断开」的时间。Windows 上宿主写完最后一帧先等对方关掉（默认 1 秒），断开来得晚。
private let aiHostCloseTimeoutMs = AIIPC.defaultCloseGraceMs + 3_000

// MARK: 夹具

/// 宿主的只读数据源：每次读状态给一个新的序号，控制台缓冲可以随时改。
final class AITestSource: AIIPCDataSource, @unchecked Sendable {
    private let lock = NSLock()
    private var sequence: Int64 = 0
    private var console: [String] = []
    private(set) var logRoot: URL?
    private(set) var statusReads = 0
    private(set) var lastRequestedConsoleLines = 0

    init(logRoot: URL? = nil) {
        self.logRoot = logRoot
    }

    func setConsole(_ lines: [String]) {
        lock.lock()
        console = lines
        lock.unlock()
    }

    func statusSnapshot() -> AIJSON {
        lock.lock()
        defer { lock.unlock() }
        sequence += 1
        statusReads += 1
        return ["seq": .int(sequence), "robot": .object(["enabled": false, "mode": "disabled"]), "batteryVolts": 12.4]
    }

    func consoleTail(lines requested: Int) -> [AIJSON] {
        lock.lock()
        defer { lock.unlock() }
        lastRequestedConsoleLines = requested
        return console.suffix(max(1, min(requested, console.count))).map {
            AIUntrustedData($0, source: .robotConsoleStdout).json
        }
    }
}

/// 一套独立的宿主：自己的端点、令牌、目录，可带审计、租约守卫与数据源。
final class AITestHost {
    enum SetupError: Error { case noDirectory }

    let endpoint: AILocalEndpoint
    let token = Array(UInt8(0)...UInt8(31))
    let audit: AIAuditLog?
    let source: AITestSource?
    let host: AIIPCHost
    /// 宿主判策略用的那一份，测试可以像桌面端一样人工改它
    let authority: AIPolicyAuthority
    /// 宿主被指定写令牌文件的位置
    let tokenFile: String
    private let directories: [URL]

    init(label: String, policy: AIPolicy = AIPolicy(level: .readOnly), audit: Bool = false,
         source: AITestSource? = AITestSource(), leaseGuard: AILeaseGuard? = nil,
         publishTokenFile: Bool = false, tokenFilePath: String? = nil,
         configure: (inout AIIPCHost.Options) -> Void = { _ in }) throws {
        var options = AIIPCHost.Options()
        options.token = token
        options.publishTokenFile = publishTokenFile
        let files: URL
        let chosen: AILocalEndpoint
        let defaultTokenFile: String
        var owned: [URL] = []
        #if os(Windows)
        // Windows 上令牌默认在 %LOCALAPPDATA% 下；测试各用各的，不碰真实用户的那一份
        files = aiTempDirectory(label)
        owned.append(files)
        chosen = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Test-\(UUID().uuidString)")
        defaultTokenFile = files.path + "\\ai-cli.token"
        #else
        // 套接字路径有长度上限，放 /tmp 下的短目录；审计与日志放普通的临时目录
        guard let sockets = aiShortTempDirectory(label) else { throw SetupError.noDirectory }
        files = aiTempDirectory(label + "-files")
        owned = [sockets, files]
        chosen = AILocalEndpoint(address: sockets.path + "/ai-cli.sock")
        defaultTokenFile = sockets.path + "/ai-cli.token"
        #endif
        let tokenFile = tokenFilePath ?? defaultTokenFile
        options.tokenFilePath = tokenFile
        configure(&options)
        endpoint = chosen
        self.tokenFile = tokenFile
        directories = owned
        if audit {
            self.audit = try AIAuditLog(directory: files)
        } else {
            self.audit = nil
        }
        self.source = source
        let authority = AIPolicyAuthority(policy: policy)
        self.authority = authority
        host = try AIIPCHost(endpoint: chosen, policy: authority, leaseGuard: leaseGuard,
                             auditLog: self.audit, source: source, options: options)
    }

    func cleanup() {
        host.stop()
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }

    func auditRecords() -> [AIAuditRecord] {
        (try? audit?.read()) ?? []
    }

    /// 用这枚令牌建一个正式客户端。readsTokenFile 为 true 时像 CLI 一样从令牌文件读，而不是直接拿着令牌。
    func client(readsTokenFile: Bool = false) -> AIIPCClient {
        var options = AIIPCClient.Options()
        options.connectTimeoutMs = 3_000
        if readsTokenFile {
            options.tokenFilePath = tokenFile
        } else {
            options.token = token
        }
        return AIIPCClient(endpoint: endpoint, options: options)
    }
}

/// 不经协议类、直接种帧的客户端：握手与滥用帧用例需要发协议类不会发的帧。
final class AIRawClient {
    let stream: AILocalStream
    private let framer: AILineFramer

    init(_ endpoint: AILocalEndpoint) throws {
        stream = try AILocalDialer.connect(to: endpoint, timeoutMs: 3_000)
        framer = AILineFramer(stream: stream)
    }

    deinit { stream.close() }

    func close() { stream.close() }

    /// 写原始字节（不补换行）。
    func write(_ data: Data, timeoutMs: Int = 5_000) -> Bool {
        stream.write(data, timeoutMs: timeoutMs)
    }

    /// 写一行文本，末尾补换行。
    @discardableResult
    func sendLine(_ text: String) -> Bool {
        framer.writeLine(Data(text.utf8), timeoutMs: 3_000)
    }

    /// 写一帧 JSON。
    @discardableResult
    func send(_ json: AIJSON) -> Bool {
        sendLine(AIJSON.encodeToString(json))
    }

    /// 读下一帧；读不到（超时、已断开）返回 nil。
    func read(timeoutMs: Int = 3_000) -> AIJSON? {
        guard case .line(let data) = framer.readLine(timeoutMs: timeoutMs) else { return nil }
        return try? AIJSON.decode(data)
    }

    func readLine(timeoutMs: Int) -> AILineFramer.Outcome {
        framer.readLine(timeoutMs: timeoutMs)
    }

    /// 发握手帧并读回应答。version 为 nil 时不带版本字段。
    func hello(token: [UInt8]?, version: Int64? = 1, id: AIJSON = .int(0)) -> AIJSON? {
        var params: [String: AIJSON] = ["client": "test-client", "clientVersion": "9.9"]
        if let token { params["token"] = .string(Data(token).base64EncodedString()) }
        var frame: [String: AIJSON] = ["id": id, "method": "hello", "params": .object(params)]
        if let version { frame["v"] = .int(version) }
        guard send(.object(frame)) else { return nil }
        return read()
    }

    /// 握手成功返回 true。
    func shakeHands(token: [UInt8]) -> Bool {
        hello(token: token)?["ok"].boolValue == true
    }

    func request(_ method: String, id: AIJSON = .int(1), params: AIJSON = [:]) -> AIJSON? {
        guard send(["id": id, "method": .string(method), "params": params]) else { return nil }
        return read()
    }
}

/// 跨线程用的开关。
final class AITestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return raised
    }
    func raise() {
        lock.lock()
        raised = true
        lock.unlock()
    }
}

func aiStart(_ fixture: AITestHost) -> Bool {
    do {
        try fixture.host.start()
        return true
    } catch {
        check(false, "start() succeeds (\(error))")
        return false
    }
}

private func aiConnect(_ client: AIIPCClient, _ label: String = "connect()") -> Bool {
    do {
        try client.connect()
        return true
    } catch {
        check(false, "\(label) (\(error))")
        return false
    }
}

/// 关掉一条会话并等宿主把它注销；会话数有上限的夹具里，下一条连接必须等这一步。
private func aiEndSession(_ fixture: AITestHost, _ client: AIIPCClient) {
    client.close()
    check(aiWaitFor { fixture.host.activeSessionCount == 0 }, "the session is released when the client goes away")
}

private func aiEndSession(_ fixture: AITestHost, _ raw: AIRawClient) {
    raw.close()
    check(aiWaitFor { fixture.host.activeSessionCount == 0 }, "the raw session is released when the client goes away")
}

/// 跑一段会抛错的调用，把客户端的失败取出来；没抛错返回 nil。
private func aiClientFailure(_ body: () throws -> Void) -> AIIPCClient.Failure? {
    do {
        try body()
        return nil
    } catch let failure as AIIPCClient.Failure {
        return failure
    } catch {
        return .protocolError("unexpected_error")
    }
}

private func aiHostFailure(_ body: () throws -> Void) -> AIIPCHost.Failure? {
    do {
        try body()
        return nil
    } catch let failure as AIIPCHost.Failure {
        return failure
    } catch {
        return nil
    }
}

/// 调一个应当成功的方法；失败记一条断言并返回 nil。
private func aiCall(_ client: AIIPCClient, _ method: String, _ params: AIJSON = [:],
                    file: StaticString = #file, line: UInt = #line) -> AIJSON? {
    do {
        return try client.call(method, params: params)
    } catch {
        check(false, "\(method) succeeds (\(error))", file: file, line: line)
        return nil
    }
}

/// 调一个应当被拒的方法，返回宿主给的拒绝；成功了、或者连接出了别的事都返回 nil。
private func aiHostDenial(_ client: AIIPCClient, _ method: String, _ params: AIJSON = [:],
                          file: StaticString = #file, line: UInt = #line) -> AIDenial? {
    do {
        _ = try client.call(method, params: params)
        check(false, "\(method) is refused", file: file, line: line)
        return nil
    } catch let failure as AIIPCClient.Failure {
        guard case .host(let denial) = failure else {
            check(false, "\(method) is refused by the host, not by the transport (\(failure))", file: file, line: line)
            return nil
        }
        return denial
    } catch {
        check(false, "\(method) is refused", file: file, line: line)
        return nil
    }
}

private func aiErrorCode(_ reply: AIJSON?) -> (code: String, message: String)? {
    guard let reply, reply["ok"].boolValue == false,
          let code = reply["error"]["code"].stringValue,
          let message = reply["error"]["message"].stringValue else { return nil }
    return (code, message)
}

private func aiDenied(_ reply: AIJSON?, _ code: String, _ message: String) -> Bool {
    aiErrorCode(reply).map { $0.code == code && $0.message == message } ?? false
}

/// 拒绝里随带的附加数据的一个字段；没有就是 null。
private func aiData(_ denial: AIDenial?, _ key: String) -> AIJSON {
    (denial?.data ?? .null)[key]
}

/// 测试用的服务端不保留取值：订阅帧比 set 晚到一步，客户端就看不到那个值。所以反复 set，直到客户端报告拿到。
private func aiSetUntilSeen(_ server: NT4Server, name: String, value: NT4Server.NT4Value, client: NT4Client) -> Bool {
    for _ in 0..<40 {
        server.set(name: name, value)
        let arrived = aiWaitFor(timeoutMs: 150) { client.get(topic: name) != nil }
        if arrived { return true }
    }
    return false
}

func aiStartNT4Server() -> (server: NT4Server, host: String, port: UInt16)? {
    let server = NT4Server(port: 0)
    server.start(loopbackOnly: true)
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let endpoint = server.listeningEndpoint { return (server, endpoint.host, endpoint.port) }
        Thread.sleep(forTimeInterval: 0.01)
    }
    server.stop()
    return nil
}

// MARK: 握手

func aiIPCHostHandshakeTests() {
    // 正确令牌。这个夹具放开会话数：下面要连着开很多条短会话，不该被上限误伤。
    guard let fixture = try? AITestHost(label: "ipc-hello", audit: true, configure: { $0.maximumSessions = 32 }) else {
        check(false, "a host fixture is built")
        return
    }
    defer { fixture.cleanup() }
    guard aiStart(fixture), let raw = try? AIRawClient(fixture.endpoint) else { return }
    check(fixture.host.isRunning, "the host reports that it is running")
    let ack = raw.hello(token: fixture.token)
    check(ack?["ok"].boolValue == true && ack?["v"].intValue == 1 && ack?["final"].boolValue == true,
          "a hello with the right token is accepted (\(String(describing: ack)))")
    check(ack?["id"].intValue == 0, "the hello id is echoed")
    check(ack?["result"]["protocol"].intValue == 1, "the acknowledgement names protocol version 1")
    check(ack?["result"]["methods"].arrayValue == AIIPC.methodNames.map(AIJSON.string), "the host names exactly its methods")
    check(ack?["result"]["policy"]["configuredLevel"].stringValue == "readOnly"
          && ack?["result"]["policy"]["ceiling"].stringValue == "read-only", "the acknowledgement reports the policy")
    let session = ack?["result"]["session"].stringValue ?? ""
    check(session.count == 16 && session.allSatisfy { $0.isHexDigit }, "a random session id is issued (\(session))")
    check(!AIJSON.encodeToString(ack ?? [:]).contains(Data(fixture.token).base64EncodedString()), "the token is never echoed")
    check(fixture.host.activeSessionCount == 1, "the session is counted")

    check(aiWaitFor { fixture.auditRecords().contains { $0.action == "attach" && $0.decision == .allowed } },
          "the accepted handshake is audited")
    let attach = fixture.auditRecords().first { $0.action == "attach" && $0.decision == .allowed }
    check(attach?.sessionID == session, "the audit entry carries the session id")
    check(attach?.parameters["client"].stringValue == "test-client"
          && attach?.parameters["clientVersion"].stringValue == "9.9", "the audit entry names the client")
    check((attach?.parameters["peer"].stringValue ?? "").contains(fixture.endpoint.address),
          "the audit entry names the peer endpoint")

    // 令牌不对：一律 UNAUTHORIZED，然后断开
    let rejectedTokens: [(String, [UInt8]?)] = [("a wrong token", Array(repeating: 0xAA, count: 32)),
                                                ("a short token", [1, 2, 3]),
                                                ("no token", nil)]
    for (label, offered) in rejectedTokens {
        guard let probe = try? AIRawClient(fixture.endpoint) else {
            check(false, "\(label): a connection opens")
            continue
        }
        let reply = probe.hello(token: offered)
        check(aiDenied(reply, "UNAUTHORIZED", "token_rejected"), "\(label) is refused as UNAUTHORIZED")
        check(reply?["id"].intValue == 0, "\(label): the hello id is still echoed")
        check(aiDisconnected(probe.readLine(timeoutMs: aiHostCloseTimeoutMs)), "\(label): the host disconnects afterwards")
        probe.close()
    }

    // 版本不对：PROTOCOL_MISMATCH，带上支持的版本与对方报的版本
    let versions: [Int64?] = [2, 0, -1, 99, nil]
    for offered in versions {
        let label = offered.map { "version \($0)" } ?? "no version"
        guard let probe = try? AIRawClient(fixture.endpoint) else {
            check(false, "\(label): a connection opens")
            continue
        }
        let reply = probe.hello(token: fixture.token, version: offered)
        check(aiDenied(reply, "PROTOCOL_MISMATCH", "unsupported_protocol_version"),
              "\(label) is refused as PROTOCOL_MISMATCH")
        check(reply?["v"].intValue == 1 && reply?["error"]["supported"].arrayValue == [.int(1)],
              "\(label): the host says it supports version 1")
        check(reply?["error"]["offered"].intValue == offered, "\(label): the refusal echoes the offered version")
        check(reply?["id"].intValue == 0, "\(label): the hello id is echoed")
        check(aiDisconnected(probe.readLine(timeoutMs: aiHostCloseTimeoutMs)), "\(label): the host disconnects afterwards")
        probe.close()
    }

    // 第一帧不是 hello
    let badFirst: [(String, String)] = [
        ("a request before hello", AIJSON.encodeToString(["id": 1, "method": "status", "params": AIJSON.object([:])])),
        ("a JSON array", "[1,2,3]"),
        ("a JSON string", "\"hello\""),
        ("a bare word", "hello"),
        ("an empty object", "{}"),
        ("an empty line", ""),
    ]
    for (label, line) in badFirst {
        guard let probe = try? AIRawClient(fixture.endpoint) else {
            check(false, "\(label): a connection opens")
            continue
        }
        check(probe.sendLine(line), "\(label): the line is written")
        let reply = probe.read()
        check(aiDenied(reply, "PROTOCOL_MISMATCH", "handshake_expected") && reply?["v"].intValue == 1,
              "\(label) is refused as a malformed handshake")
        check(aiDisconnected(probe.readLine(timeoutMs: aiHostCloseTimeoutMs)), "\(label): the host disconnects afterwards")
        probe.close()
    }

    // 永久不存在的方法：物理底线从协议层焊死。词法上读不了的帧宿主会断开，所以一个名字一条会话。
    func lexical(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        guard let first = scalars.first, first.isASCII, ("a"..."z").contains(String(first)) else { return false }
        return scalars.count <= 32 && scalars.dropFirst().allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(String($0)) || $0 == "." || $0 == "_")
        }
    }
    var wellFormed = 0
    var identifier: Int64 = 100
    for name in AIPolicy.permanentlyAbsentMethods {
        guard let probe = try? AIRawClient(fixture.endpoint), probe.shakeHands(token: fixture.token) else {
            check(false, "\(name): a session opens")
            continue
        }
        identifier += 1
        check(probe.send(["id": .int(identifier), "method": .string(name), "params": AIJSON.object([:])]), "\(name): the request is written")
        let reply = probe.read()
        check(reply?["ok"].boolValue == false && reply?["final"].boolValue == true && reply?["result"] == .null,
              "\(name) never succeeds (\(String(describing: reply)))")
        if lexical(name) {
            wellFormed += 1
            check(aiDenied(reply, "METHOD_NOT_FOUND", "unknown_method") && reply?["id"].intValue == identifier,
                  "\(name) is METHOD_NOT_FOUND")
            check(reply?["error"]["statement"].stringValue?.contains("no such method") == true,
                  "\(name): the refusal says why")
            check(probe.request("policy", id: .int(identifier + 1_000))?["ok"].boolValue == true,
                  "\(name): the session survives the refused request")
        } else {
            check(aiDenied(reply, "INVALID_ARGUMENT", "malformed_request"), "\(name) is not even a well-formed request")
            check(aiDisconnected(probe.readLine(timeoutMs: aiHostCloseTimeoutMs)), "\(name): the host disconnects afterwards")
        }
        probe.close()
    }
    check(wellFormed >= 6, "most spellings of the absent methods are well-formed names (\(wellFormed))")
    check(fixture.auditRecords().contains {
        $0.action == "estop_reset" && $0.decision == .denied && $0.errorCode == .methodNotFound && $0.reason == "unknown_method"
    }, "the refused estop_reset is audited")

    // 不在方法表里的控制类名字：全是 METHOD_NOT_FOUND，会话不受影响
    let controlNames = ["robot.enable", "robot.disable", "setMode", "mode.set.teleop", "input.stick", "nt.publish",
                        "robot.restart", "robot.reboot", "estop", "emergency.stop", "estop.reset", "policy.set", "policy.set.level"]
    // 进了方法表的控制类方法（ADR-0023）：这个宿主没有控制后端，说清楚是「没有这一部分」
    let inTable = ["enable", "disable", "mode.set", "input.set", "nt.set", "practice.start"]
    if let sweep = try? AIRawClient(fixture.endpoint), sweep.shakeHands(token: fixture.token) {
        for (index, name) in controlNames.enumerated() {
            let reply = sweep.request(name, id: .int(Int64(index)), params: .object(["mode": "teleop", "value": 1]))
            check(aiDenied(reply, "METHOD_NOT_FOUND", "unknown_method") && reply?["id"].intValue == Int64(index),
                  "\(name) is METHOD_NOT_FOUND (\(String(describing: reply)))")
        }
        for (index, name) in inTable.enumerated() {
            let reply = sweep.request(name, id: .int(Int64(100 + index)), params: .object([:]))
            check(aiDenied(reply, "UNAVAILABLE", "control_backend_not_attached") && reply?["id"].intValue == Int64(100 + index),
                  "\(name) needs a control backend (\(String(describing: reply)))")
        }
        check(sweep.request("status")?["ok"].boolValue == true, "the session is still usable afterwards")
        sweep.close()
    } else {
        check(false, "a session opens for the control-name sweep")
    }
    raw.close()
    check(aiWaitFor { fixture.auditRecords().contains { $0.action == "session.end" && $0.sessionID == session } },
          "the end of the session is audited")
    check(aiWaitFor { fixture.host.activeSessionCount == 0 }, "every session is released")

    // 握手超时
    guard let impatient = try? AITestHost(label: "ipc-timeout", configure: { $0.handshakeTimeout = 0.3 }) else {
        check(false, "a host with a short handshake deadline is built")
        return
    }
    defer { impatient.cleanup() }
    if aiStart(impatient), let silent = try? AIRawClient(impatient.endpoint) {
        let started = Date()
        let reply = silent.read(timeoutMs: 3_000)
        check(aiDenied(reply, "TIMEOUT", "handshake_timeout"), "a client that never says hello is timed out")
        let elapsed = Date().timeIntervalSince(started)
        check(elapsed >= 0.25 && elapsed < 2, "the handshake deadline is honoured (\(elapsed)s)")
        check(aiDisconnected(silent.readLine(timeoutMs: aiHostCloseTimeoutMs)), "the host disconnects after the timeout")
        silent.close()
    }

    // Off 的宿主：连上也会被拒，拒绝里带上当前档位
    guard let off = try? AITestHost(label: "ipc-off", policy: AIPolicy(level: .off), audit: true) else {
        check(false, "an Off host fixture is built")
        return
    }
    defer { off.cleanup() }
    if aiStart(off) {
        let failure = aiClientFailure { try off.client().connect() }
        check(failure == .denied(AIDenial(code: .deniedByPolicy, reason: "ai_interface_off", data: ["level": "off"])),
              "an Off host refuses sessions (\(String(describing: failure)))")
        // 被拒的会话在握手阶段登记过，回绝之后由会话线程注销（异步）：不能一直占着名额
        check(aiWaitFor(timeoutMs: 2_000) { off.host.activeSessionCount == 0 }, "a refused session does not stay counted")
        check(off.auditRecords().contains {
            $0.action == "attach" && $0.decision == .denied && $0.errorCode == .deniedByPolicy && $0.reason == "ai_interface_off"
        }, "the refused attach is audited")
    }

    // 启动与停止
    guard let lifecycle = try? AITestHost(label: "ipc-lifecycle") else {
        check(false, "a lifecycle host fixture is built")
        return
    }
    defer { lifecycle.cleanup() }
    if aiStart(lifecycle) {
        check(aiHostFailure { try lifecycle.host.start() } == .alreadyRunning, "start() twice reports already running")
        lifecycle.host.stop()
        check(!lifecycle.host.isRunning, "stop() marks the host as stopped")
        check(aiClientFailure { try lifecycle.client().connect() } == .transport(.hostNotRunning),
              "after stop() the endpoint is gone")
        lifecycle.host.stop()
        if aiStart(lifecycle) {
            let again = lifecycle.client()
            if aiConnect(again, "a client connects after a restart") {
                check(aiCall(again, "policy")?["configuredLevel"].stringValue == "readOnly", "the restarted host serves sessions")
                again.close()
            }
        }
    }
    // 宿主停下之后客户端再发请求：报的是连接断了，不是超时
    guard let halted = try? AITestHost(label: "ipc-halted") else {
        check(false, "a host fixture is built")
        return
    }
    defer { halted.cleanup() }
    if aiStart(halted) {
        let survivor = halted.client()
        if aiConnect(survivor) {
            halted.host.stop()
            let failure = aiClientFailure { _ = try survivor.call("policy") }
            check(failure == .notConnected, "a request after the host stopped reports a closed connection (\(String(describing: failure)))")
            check(!survivor.isConnected, "the client knows the connection is gone")
            survivor.close()
        }
    }
    // 同一个相对写法，两边的毛病不同：类 Unix 上它是相对路径，Windows 上它根本不是管道名
    #if os(Windows)
    let notAnEndpoint = AILocalEndpoint.Defect.notAPipeName
    #else
    let notAnEndpoint = AILocalEndpoint.Defect.relativePath
    #endif
    if let failure = aiHostFailure({
        _ = try AIIPCHost(endpoint: AILocalEndpoint(address: "relative/path"),
                          policy: AIPolicyAuthority(policy: .headlessReadOnly))
    }) {
        check(failure == .invalidEndpoint(notAnEndpoint), "a relative endpoint is refused (\(failure))")
    } else {
        check(false, "a relative endpoint is refused")
    }

    // 会话令牌由宿主自己生成时是随机的：两个宿主各不相同（夹具里的令牌是写死的，所以这里直接建宿主，不启动）
    #if os(Windows)
    let seatA = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-A-\(UUID().uuidString)")
    let seatB = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-B-\(UUID().uuidString)")
    #else
    let seatA = AILocalEndpoint(address: "/tmp/msds-ai-random/a.sock")
    let seatB = AILocalEndpoint(address: "/tmp/msds-ai-random/b.sock")
    #endif
    if let a = try? AIIPCHost(endpoint: seatA), let b = try? AIIPCHost(endpoint: seatB) {
        check(a.token.count == 32 && b.token.count == 32 && a.token != b.token, "two hosts never share a session token")
        check(a.token != Array(UInt8(0)...UInt8(31)) && Set(a.token).count > 8, "a generated token is not a run of bytes")
    } else {
        check(false, "hosts that generate their own token are built")
    }

    // 令牌文件：宿主写、客户端像 CLI 一样从文件读；文件被换掉之后读出来的令牌不被接受
    guard let published = try? AITestHost(label: "ipc-token-file", publishTokenFile: true) else {
        check(false, "a host that publishes its token is built")
        return
    }
    defer { published.cleanup() }
    guard aiStart(published) else { return }
    check((try? AITokenFile.read(atPath: published.tokenFile, expectedBytes: 32)) == published.token,
          "the token file holds the session token")
    #if !os(Windows)
    check(published.tokenFile == published.endpoint.tokenFilePath(environment: { _ in nil }),
          "by default the token file sits next to the socket")
    check(aiPosixPermissions(URL(fileURLWithPath: published.tokenFile)) == 0o600, "the token file is 0600")
    check(aiPosixPermissions(URL(fileURLWithPath: published.endpoint.directory)) == 0o700, "the socket directory is 0700")
    check(aiPosixPermissions(URL(fileURLWithPath: published.endpoint.address)) == 0o600, "the socket is 0600")
    #endif
    let fromFile = published.client(readsTokenFile: true)
    if aiConnect(fromFile, "a client reads the token from the published file") {
        check(aiCall(fromFile, "policy")?["configuredLevel"].stringValue == "readOnly", "the client from the token file can call methods")
        fromFile.close()
    }
    // 把令牌文件换成别的 32 字节：之后连不上
    _ = try? AITokenFile.write(Array(repeating: 0x5A, count: 32), toPath: published.tokenFile)
    check(aiClientFailure { try published.client(readsTokenFile: true).connect() } == .unauthorized,
          "a token file that was replaced is rejected")

    #if !os(Windows)
    // 令牌文件写不进不可信的目录：宿主不起，端点也不留
    let wide = aiTempDirectory("ipc-token-wide")
    defer { try? FileManager.default.removeItem(at: wide) }
    aiMakeDirectory(wide.appendingPathComponent("open"), permissions: 0o755)
    let blocked = wide.path + "/open/ai-cli.token"
    if let stubborn = try? AITestHost(label: "ipc-token-blocked", publishTokenFile: true, tokenFilePath: blocked) {
        defer { stubborn.cleanup() }
        if let failure = aiHostFailure({ try stubborn.host.start() }) {
            var refused = false
            if case .tokenFile = failure { refused = true }
            check(refused, "a token file that cannot be written stops the host (\(failure))")
        } else {
            check(false, "a token file that cannot be written stops the host")
        }
        check(!stubborn.host.isRunning, "the host is not left running")
        check(!FileManager.default.fileExists(atPath: blocked), "no token file appears in the untrusted directory")
        check(aiDialFailure(stubborn.endpoint) == .hostNotRunning, "no endpoint is left behind")
    }
    #endif
}

// MARK: 方法

func aiIPCHostMethodsTests() {
    guard let fixture = try? AITestHost(label: "ipc-methods", audit: true), let source = fixture.source else {
        check(false, "a host fixture with a data source is built")
        return
    }
    defer { fixture.cleanup() }
    guard aiStart(fixture) else { return }
    let client = fixture.client()
    guard aiConnect(client) else { return }
    defer { client.close() }
    check(client.isConnected, "the client is connected")
    check(client.handshake?["methods"].arrayValue == AIIPC.methodNames.map(AIJSON.string), "the handshake lists the methods")

    // schema / policy
    let schema = aiCall(client, "schema")
    check(schema?["protocol"].intValue == 1 && schema?["ceiling"].stringValue == "read-only",
          "schema reports the protocol and its ceiling")
    check(schema?["methods"].arrayValue?.count == AIIPC.methods.count, "schema lists every method")
    check(schema?["limits"]["maximumLineBytes"].intValue == Int64(AIIPC.defaultMaximumLineBytes), "schema reports the line limit")
    let policy = aiCall(client, "policy")
    check(policy?["configuredLevel"].stringValue == "readOnly" && policy?["ceiling"].stringValue == "read-only",
          "policy reports the host's level")
    check(policy?["policy"]["level"].stringValue == "readOnly" && policy?["policy"]["allows"]["attach"].boolValue == true
          && policy?["policy"]["allows"]["control"].boolValue == false, "policy shows what the level allows")
    check(policy?["effectiveLevel"] == .null && policy?["lease"] == .null, "without a lease guard there is no effective level")

    // status：每次都是现取的
    let first = aiCall(client, "status")
    let second = aiCall(client, "status")
    check((first?["snapshot"]["seq"].intValue ?? 0) + 1 == second?["snapshot"]["seq"].intValue,
          "status is read fresh on every call")
    check(first?["snapshot"]["robot"]["enabled"].boolValue == false, "status carries the snapshot")

    // console.tail
    var console = (1...150).map { String(format: "line-%03d", $0) }
    console[148] = "red\u{1B}[31m\u{202E}text"
    console[149] = "tab\tx\r\u{7F}"
    source.setConsole(console)
    let lines = aiCall(client, "console.tail")?["lines"].arrayValue ?? []
    check(lines.count == 100 && source.lastRequestedConsoleLines == 100, "console.tail defaults to 100 lines (\(lines.count))")
    check(lines.first?["text"].stringValue == "line-051" && lines.count == 100, "the tail is the last 100 lines")
    check(lines.allSatisfy { $0["untrusted"].boolValue == true && $0["source"].stringValue == "robot.console.stdout" },
          "every console line is wrapped as untrusted data")
    let escaped = lines.count == 100 ? lines[98]["text"].stringValue ?? "" : ""
    check(!escaped.isEmpty && !escaped.utf8.contains(0x1B) && !escaped.unicodeScalars.contains { $0.value == 0x202E },
          "terminal escape and bidi control characters are escaped in console lines (\(escaped))")
    let carriage = lines.count == 100 ? lines[99]["text"].stringValue ?? "" : ""
    check(!carriage.utf8.contains(0x0D) && !carriage.utf8.contains(0x7F), "carriage returns and DEL are escaped (\(carriage))")
    let short = aiCall(client, "console.tail", ["lines": 5])?["lines"].arrayValue ?? []
    check(short.count == 5 && short.first?["text"].stringValue == "line-146", "console.tail honours lines")

    let badConsole: [(AIJSON, String)] = [(["lines": 0], "invalid_lines"), (["lines": 1001], "invalid_lines"),
                                          (["lines": "5"], "invalid_lines"), (["lines": 2.5], "invalid_lines"),
                                          (["lines": -1], "invalid_lines")]
    for (params, reason) in badConsole {
        let denial = aiHostDenial(client, "console.tail", params)
        check(denial == AIDenial(code: .invalidArgument, reason: reason),
              "console.tail \(AIJSON.encodeToString(params)) is \(reason)")
    }

    // watch：有界的流
    var frames: [(AIJSON, Bool)] = []
    let started = Date()
    do {
        try client.stream("watch", params: ["count": 3, "intervalMs": 100]) { frames.append(($0, $1)) }
    } catch {
        check(false, "watch streams (\(error))")
    }
    let elapsed = Date().timeIntervalSince(started)
    check(frames.map { $0.1 } == [false, false, true], "three frames, only the last is final (\(frames.map { $0.1 }))")
    check(frames.map { $0.0["seq"].intValue } == [1, 2, 3], "frames are numbered from 1")
    let sequence = frames.compactMap { $0.0["snapshot"]["seq"].intValue }
    check(sequence.count == 3 && zip(sequence, sequence.dropFirst()).allSatisfy { $0.0 < $0.1 },
          "each frame carries a fresh snapshot")
    check(elapsed >= 0.15 && elapsed < 5, "the interval is honoured (\(elapsed)s)")
    check(frames.allSatisfy { $0.0["lease"] == .null }, "frames carry the lease report (null without a lease guard)")

    var bounded: [(AIJSON, Bool)] = []
    do {
        try client.stream("watch", params: ["durationMs": 330, "intervalMs": 100]) { bounded.append(($0, $1)) }
    } catch {
        check(false, "watch honours durationMs (\(error))")
    }
    check(bounded.count >= 3 && bounded.count <= 12 && bounded.last?.1 == true,
          "durationMs bounds the stream (\(bounded.count) frames)")
    var single: [(AIJSON, Bool)] = []
    do {
        _ = try client.stream("watch") { single.append(($0, $1)) }
    } catch {
        check(false, "watch without parameters (\(error))")
    }
    check(single.count == 1 && single[0].1 == true, "watch without parameters yields exactly one final frame")
    check(aiCall(client, "policy") != nil, "the session is still usable after streams")

    let badWatch: [(AIJSON, String)] = [(["count": 0], "invalid_count"), (["count": 1001], "invalid_count"),
                                        (["durationMs": 60_001], "invalid_durationMs"), (["durationMs": -5], "invalid_durationMs"),
                                        (["intervalMs": 50], "invalid_intervalMs"), (["intervalMs": 5001], "invalid_intervalMs"),
                                        (["count": "x"], "invalid_count")]
    for (params, reason) in badWatch {
        let denial = aiHostDenial(client, "watch", params)
        check(denial == AIDenial(code: .invalidArgument, reason: reason),
              "watch \(AIJSON.encodeToString(params)) is \(reason)")
    }
    check(aiCall(client, "policy") != nil, "the session survives refused stream parameters")

    // 命令表里没有的方法
    let absent = aiHostDenial(client, "estop_reset")
    check(absent?.code == .methodNotFound && absent?.reason == "unknown_method", "estop_reset is METHOD_NOT_FOUND")
    check(aiData(absent, "statement").stringValue?.contains("no such method") == true, "the refusal carries the statement")
    check(aiHostDenial(client, "robot.disable") == absent, "robot.disable is METHOD_NOT_FOUND in the same way")
    check(aiClientFailure { _ = try client.call("Not A Method") } == .protocolError("bad_method_name"),
          "a malformed method name is refused client-side")
    check(client.isConnected, "the session is still open")

    // NT4 没挂上
    let offline = AIDenial(code: .notConnected, reason: "nt4_not_connected")
    check(aiHostDenial(client, "nt.list") == offline, "nt.list without NT4 is NOT_CONNECTED")
    check(aiHostDenial(client, "nt.get", ["topic": "/X"]) == offline, "nt.get without NT4 is NOT_CONNECTED")
    // 参数不对也先报没连上：宿主不替一个不存在的连接解释参数
    check(aiHostDenial(client, "nt.get", ["topic": ""]) == offline, "nt.get without NT4 is NOT_CONNECTED whatever the topic")
    let watchStarted = Date()
    if case .host(let denial)? = aiClientFailure({ _ = try client.stream("nt.watch", params: ["durationMs": 1500]) { _, _ in } }) {
        check(denial == offline, "nt.watch without NT4 is NOT_CONNECTED")
    } else {
        check(false, "nt.watch without NT4 fails")
    }
    check(Date().timeIntervalSince(watchStarted) < 1, "nt.watch without NT4 fails at once")
    // 这条流没有开始过：审计里只留一条 failed，不先记 allowed（#171 把这次裁决挪到了放行记录之前）
    let offlineStreams = fixture.auditRecords().filter { $0.action == "nt.watch" }.reversed()
    check(offlineStreams.map(\.decision) == [.failed] && offlineStreams.first?.errorCode == .notConnected,
          "an nt.watch stream that cannot start leaves one failed audit record, with no allowed before it (\(offlineStreams.map { "\($0.decision.rawValue):\($0.reason ?? "-")" }))")
    check(aiHostDenial(client, "logs.list") == AIDenial(code: .unavailable, reason: "log_directory_not_attached"),
          "logs.list without a log directory is UNAVAILABLE")

    // 审计：每个方法一条
    let records = fixture.auditRecords()
    check(records.contains {
        $0.action == "console.tail" && $0.decision == .denied && $0.errorCode == .invalidArgument && $0.reason == "invalid_lines"
    }, "refused parameters are audited")
    check(records.contains { $0.action == "watch" && $0.decision == .allowed }, "allowed streams are audited")
    check(records.contains {
        $0.action == "estop_reset" && $0.decision == .denied && $0.errorCode == .methodNotFound
    }, "the absent method is audited through the client too")

    // 没有数据源的宿主
    guard let bare = try? AITestHost(label: "ipc-bare", source: nil) else {
        check(false, "a host without a data source is built")
        return
    }
    defer { bare.cleanup() }
    guard aiStart(bare) else { return }
    let bareClient = bare.client()
    guard aiConnect(bareClient) else { return }
    defer { bareClient.close() }
    check(aiHostDenial(bareClient, "status") == AIDenial(code: .unavailable, reason: "status_source_not_attached"),
          "status without a source")
    check(aiHostDenial(bareClient, "console.tail") == AIDenial(code: .unavailable, reason: "console_source_not_attached"),
          "console.tail without a source")
    let noLogs = AIDenial(code: .unavailable, reason: "log_directory_not_attached")
    check(aiHostDenial(bareClient, "logs.list") == noLogs, "logs.list without a directory")
    check(aiHostDenial(bareClient, "logs.export", ["path": "x.dslog"]) == noLogs, "logs.export without a directory")
    if case .host(let denial)? = aiClientFailure({ _ = try bareClient.stream("watch") { _, _ in } }) {
        check(denial == AIDenial(code: .unavailable, reason: "status_source_not_attached"), "watch without a source")
    } else {
        check(false, "watch without a source fails")
    }
    check(aiCall(bareClient, "policy")?["configuredLevel"].stringValue == "readOnly", "policy works without a source")
    check(aiCall(bareClient, "schema")?["protocol"].intValue == 1, "schema works without a source")
    check(aiClientFailure { _ = try AIIPCClient(endpoint: bare.endpoint).call("policy") } == .notConnected,
          "a client that never connected reports not connected")

    // 带租约守卫的宿主：policy 与 watch 帧带生效档位
    let guarded = try? AITestHost(label: "ipc-lease", audit: true,
                                  leaseGuard: AILeaseGuard(policy: AIPolicy(level: .readOnly), clock: AIHostConstantClock()))
    guard let leaseHost = guarded else {
        check(false, "a host with a lease guard is built")
        return
    }
    defer { leaseHost.cleanup() }
    guard aiStart(leaseHost) else { return }
    let leaseClient = leaseHost.client()
    guard aiConnect(leaseClient) else { return }
    defer { leaseClient.close() }
    let leasePolicy = aiCall(leaseClient, "policy")
    check(leasePolicy?["effectiveLevel"].stringValue == "readOnly", "policy reports the effective level")
    check(leasePolicy?["lease"]["idleDowngraded"].boolValue == false && leasePolicy?["lease"]["activeLease"] == .null,
          "policy reports the lease state")
    var leaseFrames: [(AIJSON, Bool)] = []
    do {
        _ = try leaseClient.stream("watch") { leaseFrames.append(($0, $1)) }
    } catch {
        check(false, "watch on a guarded host (\(error))")
    }
    check(leaseFrames.count == 1 && leaseFrames.first?.0["lease"]["effectiveLevel"].stringValue == "readOnly",
          "watch frames carry the lease report on a guarded host")
}

// MARK: #397：policy / watch 帧里的 lease 报告

/// policy 与 watch 帧里的 lease 报告：空闲撤权计时器不在走时 idleSecondsRemaining 写 null，在走时写数值。
/// 读请求裁决前会推进守卫；policy 帧要报生效档位，取值时同样推进，到点即降级。
private func aiIPCHostIdleCountdownTests() {
    /// 回复里的 lease 报告；没有就是 null。
    func leaseOf(_ reply: AIJSON?) -> AIJSON { reply?["lease"] ?? .null }
    func idleNumber(_ lease: AIJSON) -> Double? { lease["idleSecondsRemaining"].doubleValue }
    func idleText(_ lease: AIJSON) -> String { idleNumber(lease).map { "\($0)" } ?? "null" }
    func watchLease(_ client: AIIPCClient, _ label: String) -> AIJSON? {
        var frames: [AIJSON] = []
        do {
            _ = try client.stream("watch") { frame, _ in frames.append(frame) }
        } catch {
            check(false, "#397 \(label)：watch（\(error)）")
            return nil
        }
        guard frames.count == 1 else {
            check(false, "#397 \(label)：watch 给出一帧（\(frames.count)）")
            return nil
        }
        return frames.first?["lease"]
    }

    // 默认落点 Read-Only、宿主也是 Read-Only：没有空闲撤权计时器，等再久也是 null
    do {
        let clock = AIManualClock()
        let fixture = try AITestHost(label: "ipc-idle-397-ro", policy: AIPolicy(level: .readOnly), audit: true,
                                     leaseGuard: AILeaseGuard(policy: AIPolicy(level: .readOnly), clock: clock))
        defer { fixture.cleanup() }
        guard aiStart(fixture) else { return }
        let client = fixture.client()
        guard aiConnect(client) else { return }
        defer { client.close() }
        clock.advance(by: 7_200)
        check(aiCall(client, "status") != nil, "#397 Read-Only 宿主：空闲两小时后 status 照常可读")
        let report = leaseOf(aiCall(client, "policy"))
        check(report["idleSecondsRemaining"].isNull && report["idleDowngraded"].boolValue == false
              && report["effectiveLevel"].stringValue == "readOnly",
              "#397 Read-Only 宿主：policy 帧的 idleSecondsRemaining 为 null（\(String(describing: report))）")
        let watched = watchLease(client, "Read-Only 宿主")
        check(watched?["idleSecondsRemaining"].isNull == true, "#397 Read-Only 宿主：watch 帧同样为 null")
        check(!fixture.auditRecords().contains { $0.action == "lease.event" && $0.reason == "idleRevoked" },
              "#397 Read-Only 宿主：没有降级事件")
    } catch {
        check(false, "#397 Read-Only 宿主（\(error)）")
    }

    // Sim-Only、默认落点：计时器在走，报数值；到点后由下一条读请求推进守卫，之后改回 null
    do {
        let clock = AIManualClock()
        var policy = AIPolicy.preset(.simOnly)
        policy.guardrails.idleRevokeSeconds = 2
        let fixture = try AITestHost(label: "ipc-idle-397-sim", policy: policy, audit: true,
                                     leaseGuard: AILeaseGuard(policy: policy, clock: clock))
        defer { fixture.cleanup() }
        guard aiStart(fixture) else { return }
        let client = fixture.client()
        guard aiConnect(client) else { return }
        defer { client.close() }
        let fresh = leaseOf(aiCall(client, "policy"))
        check(idleNumber(fresh) == 2 && fresh["idleDowngraded"].boolValue == false,
              "#397 Sim-Only 宿主：计时器在走，policy 帧报 2 秒（\(String(describing: fresh))）")
        clock.advance(by: 1)
        check(idleNumber(leaseOf(aiCall(client, "policy"))) == 1,
              "#397 Sim-Only 宿主：一秒后报 1 秒（\(idleText(leaseOf(aiCall(client, "policy"))))）")
        clock.advance(by: 1)
        // policy 帧报生效档位之前先推进守卫：到点即降级，帧里已经不带倒计时
        let dueReply = aiCall(client, "policy")
        let due = leaseOf(dueReply)
        check(due["idleDowngraded"].boolValue == true && due["idleSecondsRemaining"].isNull
              && due["effectiveLevel"].stringValue == "readOnly" && dueReply?["configuredLevel"].stringValue == "simOnly",
              "#397 Sim-Only 宿主：到点后的 policy 帧已降级、不带倒计时（\(String(describing: dueReply ?? .null))）")
        let watched = watchLease(client, "Sim-Only 宿主")
        check(watched?["idleSecondsRemaining"].isNull == true && watched?["idleDowngraded"].boolValue == true
              && watched?["effectiveLevel"].stringValue == "readOnly",
              "#397 Sim-Only 宿主：降级后的 watch 帧同样不带倒计时（\(String(describing: watched ?? .null))）")
        let after = leaseOf(aiCall(client, "policy"))
        check(after["idleSecondsRemaining"].isNull && after["idleDowngraded"].boolValue == true,
              "#397 Sim-Only 宿主：降级后 policy 帧一直是 null（\(String(describing: after))）")
        // 守卫事件随下一条留审计的请求落盘
        check(aiCall(client, "status") != nil, "#397 Sim-Only 宿主：降级到 Read-Only 之后读请求照常")
        let idle = fixture.auditRecords().filter { $0.action == "lease.event" && $0.reason == "idleRevoked" }
        check(idle.count == 1 && idle.first?.parameters["from"].stringValue == "simOnly"
              && idle.first?.parameters["to"].stringValue == "readOnly",
              "#397 Sim-Only 宿主：降级事件落在审计里（\(idle.count)）")
    } catch {
        check(false, "#397 Sim-Only 宿主（\(error)）")
    }

    // 撤权落点 Off：Read-Only 宿主也有计时器，照报数值；降级之后是 null
    do {
        let clock = AIManualClock()
        var policy = AIPolicy(level: .readOnly)
        policy.guardrails.idleRevokeSeconds = 1
        var timing = AILeaseGuard.Timing()
        timing.idleRevokeTarget = .off
        let fixture = try AITestHost(label: "ipc-idle-397-off", policy: policy, audit: true,
                                     leaseGuard: AILeaseGuard(policy: policy, clock: clock, timing: timing))
        defer { fixture.cleanup() }
        guard aiStart(fixture) else { return }
        let client = fixture.client()
        guard aiConnect(client) else { return }
        defer { client.close() }
        check(idleNumber(leaseOf(aiCall(client, "policy"))) == 1,
              "#397 落点 Off：Read-Only 宿主也报倒计时（\(idleText(leaseOf(aiCall(client, "policy"))))）")
        clock.advance(by: 0.6)
        check(aiCall(client, "status") != nil, "#397 落点 Off：0.6 秒后的读请求照常放行并重新起算")
        clock.advance(by: 0.5)
        check(idleNumber(leaseOf(aiCall(client, "policy"))) == 0.5,
              "#397 落点 Off：读请求之后空闲计时从那次请求起算（\(idleText(leaseOf(aiCall(client, "policy"))))）")
        clock.advance(by: 0.6)
        check(aiHostDenial(client, "status")?.reason == "ai_interface_off", "#397 落点 Off：到点后读请求被拒")
        let after = leaseOf(aiCall(client, "policy"))
        check(after["idleSecondsRemaining"].isNull && after["idleDowngraded"].boolValue == true
              && after["effectiveLevel"].stringValue == "off",
              "#397 落点 Off：降级到 Off 之后不再带倒计时（\(String(describing: after))）")
    } catch {
        check(false, "#397 落点 Off 的宿主（\(error)）")
    }
}

private struct AIHostConstantClock: AIMonotonicClock {
    func now() -> TimeInterval { 100 }
}

// MARK: 滥用帧

func aiIPCHostAbuseTests() {
    // 会话数上限设成 1：任何一条会话没收干净，下一条就会拿到「会话已满」，所以每条都等到注销。
    guard let fixture = try? AITestHost(label: "ipc-abuse", audit: true, configure: {
        $0.maximumRequestsPerSecond = 20
        $0.maximumSessions = 1
    }) else {
        check(false, "a host fixture is built")
        return
    }
    defer { fixture.cleanup() }
    guard aiStart(fixture) else { return }

    // 没有换行的洪水：超过单行上限就回 EXCEEDED_LIMIT 并断开，宿主自己没事
    let chunk = Data(repeating: 0x61, count: 64 * 1024)
    for afterHandshake in [true, false] {
        guard let flood = try? AIRawClient(fixture.endpoint) else {
            check(false, "a connection opens for the flood")
            continue
        }
        if afterHandshake { check(flood.shakeHands(token: fixture.token), "the flood starts from a live session") }
        for _ in 0..<17 {
            if !flood.write(chunk, timeoutMs: 5_000) { break }
        }
        let reply = flood.read(timeoutMs: 5_000)
        check(aiDenied(reply, "EXCEEDED_LIMIT", "line_too_large")
              && reply?["error"]["limit"].intValue == Int64(AIIPC.defaultMaximumLineBytes),
              "an unterminated flood is refused as EXCEEDED_LIMIT (after a handshake: \(afterHandshake))")
        check(aiDisconnected(flood.readLine(timeoutMs: aiHostCloseTimeoutMs)), "the host disconnects after the flood")
        flood.close()
        check(aiWaitFor { fixture.host.activeSessionCount == 0 }, "the flooded session is released (\(afterHandshake))")
    }
    check(fixture.auditRecords().contains {
        $0.decision == .denied && $0.errorCode == .exceededLimit && $0.reason == "line_too_large"
    }, "the flood is audited")

    // 不合规矩的帧：回一个错误就断开
    let malformed: [(String, String)] = [
        ("a non-JSON line", "this is not json"),
        ("a request without an id", "{\"method\":\"status\"}"),
        ("an id that is an object", "{\"id\":{\"a\":1},\"method\":\"status\"}"),
        ("params that are not an object", "{\"id\":1,\"method\":\"status\",\"params\":[1,2]}"),
        ("a nesting depth past the limit", String(repeating: "[", count: 40) + String(repeating: "]", count: 40)),
        ("a method name that is too long", "{\"id\":1,\"method\":\"" + String(repeating: "a", count: 40) + "\"}"),
    ]
    for (label, line) in malformed {
        guard let probe = try? AIRawClient(fixture.endpoint) else {
            check(false, "\(label): a connection opens")
            continue
        }
        if !probe.shakeHands(token: fixture.token) {
            check(false, "\(label): a session opens")
            probe.close()
            continue
        }
        check(probe.sendLine(line), "\(label): the line is written")
        check(aiDenied(probe.read(), "INVALID_ARGUMENT", "malformed_request"), "\(label) is refused as a malformed request")
        check(aiDisconnected(probe.readLine(timeoutMs: aiHostCloseTimeoutMs)), "\(label): the host disconnects")
        aiEndSession(fixture, probe)
    }
    check(fixture.auditRecords().contains {
        $0.action == "ipc.frame" && $0.decision == .denied && $0.errorCode == .invalidArgument
            && $0.reason == "malformed_request"
    }, "the malformed frames are audited")

    // 限速：一秒内的请求超过上限后回 RATE_LIMITED，连接不断
    guard let burst = try? AIRawClient(fixture.endpoint), burst.shakeHands(token: fixture.token) else {
        check(false, "a session opens for the burst")
        return
    }
    Thread.sleep(forTimeInterval: 1.1)
    var lines = Data()
    for index in 1...25 {
        lines.append(AIJSON.encodeLine(["id": .int(Int64(index)), "method": "status"]))
    }
    check(burst.write(lines, timeoutMs: 5_000), "the burst is written")
    var answered = 0
    var limited = 0
    var normal = 0
    for _ in 0..<25 {
        guard let reply = burst.read(timeoutMs: 3_000) else { break }
        answered += 1
        if aiDenied(reply, "RATE_LIMITED", "too_many_requests") {
            limited += 1
        } else if reply["ok"].boolValue == true {
            normal += 1
        }
    }
    check(answered == 25 && limited == 5 && normal == 20, "requests past the limit are rate limited (\(limited) of 25)")
    Thread.sleep(forTimeInterval: 1.1)
    check(burst.request("policy")?["ok"].boolValue == true, "the connection survives the rate limit")
    aiEndSession(fixture, burst)
    // 每个窗口只记第一条限速：两次洪水各留一条，不多不少
    check(aiWaitFor { fixture.auditRecords().filter { $0.action == "ipc.rate" }.count == 1 },
          "the rate limited burst is audited once")

    // 正式客户端同样拿得到限速的结果，而不是被当成协议错误踢掉
    let limitedClient = fixture.client()
    guard aiConnect(limitedClient) else { return }
    var limitedCalls = 0
    var allowedCalls = 0
    for _ in 0..<25 {
        do {
            _ = try limitedClient.call("policy")
            allowedCalls += 1
        } catch let failure as AIIPCClient.Failure {
            if case .host(let denial) = failure, denial == AIDenial(code: .rateLimited, reason: "too_many_requests") {
                limitedCalls += 1
            } else {
                check(false, "a rate limited call surfaces RATE_LIMITED (\(failure))")
            }
        } catch {
            check(false, "a rate limited call surfaces RATE_LIMITED")
        }
    }
    check(limitedCalls == 5 && allowedCalls == 20, "the client surfaces RATE_LIMITED on calls (\(limitedCalls) of 25)")
    check(limitedClient.isConnected, "the client stays connected after a rate limited call")
    aiEndSession(fixture, limitedClient)
    let rateRecords = fixture.auditRecords().filter { $0.action == "ipc.rate" }
    check(rateRecords.count == 2 && rateRecords.allSatisfy {
        $0.decision == .denied && $0.errorCode == .rateLimited && $0.reason == "too_many_requests"
    }, "each rate limited window leaves exactly one audit entry (\(rateRecords.count))")

    // 会话数上限：满了就回绝，回绝里说原因；腾出位置后又能连
    let first = fixture.client()
    guard aiConnect(first) else { return }
    check(fixture.host.activeSessionCount == 1, "the first session is counted")
    let full = AIDenial(code: .rateLimited, reason: "too_many_sessions")
    if let failure = aiClientFailure({ try fixture.client().connect() }) {
        check(failure == .denied(full), "a second concurrent session is refused (\(failure))")
    } else {
        check(false, "a second concurrent session is refused")
    }
    check(fixture.host.activeSessionCount == 1, "the refused session is not counted")
    // 连不上要报出来：用 if let 静默跳过的话，后面只有「审计里有几条回绝」这一条会失败，看不出是拨号没成
    if let raw = try? AIRawClient(fixture.endpoint) {
        let reply = raw.hello(token: fixture.token, id: .int(77))
        check(aiDenied(reply, "RATE_LIMITED", "too_many_sessions") && reply?["id"].intValue == 77,
              "the refusal names the reason and echoes the id")
        check(aiDisconnected(raw.readLine(timeoutMs: aiHostCloseTimeoutMs)), "the host disconnects after the refusal")
        raw.close()
    } else {
        check(false, "a raw client reaches a full host")
    }
    if let mute = try? AIRawClient(fixture.endpoint) {
        // 一句话不说的多余连接：等一小会儿之后照样回绝，接受循环不会被它卡死
        let started = Date()
        let reply = mute.read(timeoutMs: 4_000)
        let elapsed = Date().timeIntervalSince(started)
        check(aiDenied(reply, "RATE_LIMITED", "too_many_sessions"), "a refused connection that never speaks is still answered")
        check(elapsed >= 0.9 && elapsed < 3, "the refusal does not wait for the full handshake deadline (\(elapsed)s)")
        check(aiDisconnected(mute.readLine(timeoutMs: aiHostCloseTimeoutMs)), "the host disconnects after the refusal")
        mute.close()
    } else {
        check(false, "a silent raw client reaches a full host")
    }
    // 失败时把审计里到底有什么写进断言：记录总数、回绝条数、最后几条的动作与原因、读取错误、最近一次写入失败
    var auditNote = "not read"
    check(aiWaitFor {
        do {
            let records = try fixture.audit?.read() ?? []
            let refusals = records.filter { $0.reason == "too_many_sessions" }.count
            auditNote = "records=\(records.count) refusals=\(refusals) last=\(records.suffix(8).reversed().map { "\($0.action):\($0.reason ?? "-")" }.joined(separator: " "))"
            return refusals >= 3
        } catch {
            auditNote = "the audit file cannot be read: \(error)"
            return false
        }
    }, "the refusals are audited (\(auditNote); lastWriteFailure=\(String(describing: fixture.audit?.lastWriteFailure)))")
    check(first.isConnected && aiCall(first, "policy") != nil, "the session that holds the slot keeps working")
    aiEndSession(fixture, first)
    let third = fixture.client()
    if aiConnect(third, "a session opens once a slot is free") {
        check(fixture.host.activeSessionCount == 1, "the freed slot is reused")
        third.close()
    }
}

// MARK: 断开前等对方关闭

/// Windows 上服务端一断开，对方还没读走的数据就被丢弃，回绝之后立刻断开，对方可能只看到连接断了、
/// 拿不到原因。所以最后一帧写完之后宿主先等对方关掉它那一端，到时间才自己断开。
/// 别的平台默认不等，这里显式打开来验这段逻辑。
func aiIPCHostCloseGraceTests() {
    #if os(Windows)
    check(AIIPC.defaultCloseGraceMs > 0, "the host waits for its peer by default on Windows")
    #else
    check(AIIPC.defaultCloseGraceMs == 0, "the host does not wait by default where the kernel keeps written bytes for the peer")
    #endif
    check(AIIPCHost.Options().closeGraceMs == AIIPC.defaultCloseGraceMs, "the host starts from the platform default")

    let graceMs = 1_500
    let wrongToken = [UInt8](repeating: 0x5A, count: AIIPC.tokenByteCount)
    guard let fixture = try? AITestHost(label: "ipc-grace", configure: { $0.closeGraceMs = graceMs }) else {
        check(false, "a host fixture with a close grace is built")
        return
    }
    defer { fixture.cleanup() }
    guard aiStart(fixture) else { return }

    // 对方读完回绝帧却赖着不关：宽限期内连接一直在，到时间宿主自己断开，不会一直陪着
    guard let stubborn = try? AIRawClient(fixture.endpoint) else {
        check(false, "a connection opens for the stubborn peer")
        return
    }
    check(aiDenied(stubborn.hello(token: wrongToken), "UNAUTHORIZED", "token_rejected"),
          "the refusal reaches a peer that will not close")
    let refusedAt = DispatchTime.now().uptimeNanoseconds
    check(stubborn.readLine(timeoutMs: 300) == .timedOut, "the host keeps the connection open after the refusal")
    let outcome = stubborn.readLine(timeoutMs: graceMs + 6_000)
    let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - refusedAt) / 1_000_000)
    check(aiDisconnected(outcome), "the host disconnects by itself when the grace runs out (\(outcome))")
    check(elapsedMs >= graceMs - 500 && elapsedMs <= graceMs + 4_000,
          "the host waits about the grace period before it disconnects (\(elapsedMs) ms)")
    check(aiWaitFor { fixture.host.activeSessionCount == 0 }, "the session is released once the grace runs out")
    stubborn.close()

    // 对方读完就关：宿主随即放手，不等满
    guard let polite = try? AIRawClient(fixture.endpoint) else {
        check(false, "a connection opens for the polite peer")
        return
    }
    check(aiDenied(polite.hello(token: wrongToken), "UNAUTHORIZED", "token_rejected"),
          "the refusal reaches a peer that closes right away")
    check(fixture.host.activeSessionCount == 1 && polite.readLine(timeoutMs: 150) == .timedOut,
          "the host is still holding the connection for the peer that has not closed yet")
    polite.close()
    check(aiWaitFor(timeoutMs: graceMs - 500) { fixture.host.activeSessionCount == 0 },
          "the host lets go as soon as the peer closes, without waiting out the grace")
}

// MARK: NT4 与日志

func aiIPCHostNT4AndLogsTests() {
    // 日志目录：一份好的 .dslog、一份改坏的 .wpilog、一份不支持的类型、子目录里一份 .dsrec
    let logs = aiTempDirectory("ipc-logs")
    defer { try? FileManager.default.removeItem(at: logs) }
    do {
        let writer = try DSLogWriter(fileURL: logs.appendingPathComponent("session.dslog"))
        for index in 0..<5 {
            writer.append(DSLogEntry(tripTimeMs: 1, batteryVolts: Float(11 + index), dsTeleop: index > 0,
                                     dsDisabled: index == 0, robotTeleop: index > 0, robotDisabled: index == 0))
        }
        writer.close()
    } catch {
        check(false, "a .dslog is written for the test (\(error))")
        return
    }
    // WPILOG 头 12 字节（魔数 6 + 版本 2 + 扩展头长度 u32 小端）；后面一条记录头声称的字段比文件里有的多
    let broken = Data("WPILOG".utf8) + Data([0x01, 0x00, 0, 0, 0, 0]) + Data([0x0F, 0x01, 0x02])
    check(FileManager.default.createFile(atPath: logs.path + "/broken.wpilog", contents: broken),
          "a damaged .wpilog is planted")
    check(FileManager.default.createFile(atPath: logs.path + "/notes.txt", contents: Data("not a log".utf8)),
          "an unsupported file is planted")
    // .dsrec：魔数 8 字节 + 一条记录（时间 f32 大端、方向 u8、长度 u32 大端、载荷）
    let recorder = Data("GHDSREC1".utf8) + Data([0x3F, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x01, 0x02])
    do {
        try FileManager.default.createDirectory(at: logs.appendingPathComponent("sub", isDirectory: true),
                                                withIntermediateDirectories: false)
        check(FileManager.default.createFile(atPath: logs.path + "/sub/inner.dsrec", contents: recorder),
              "a .dsrec is planted in a subdirectory")
    } catch {
        check(false, "a subdirectory is created for the test (\(error))")
    }

    guard let fixture = try? AITestHost(label: "ipc-logfiles", audit: true, source: AITestSource(logRoot: logs)) else {
        check(false, "a host fixture with a log directory is built")
        return
    }
    defer { fixture.cleanup() }
    guard aiStart(fixture) else { return }
    let client = fixture.client()
    guard aiConnect(client) else { return }
    defer { client.close() }

    let listing = aiCall(client, "logs.list")
    check(listing?["directory"].stringValue == AISafePath.canonicalURL(logs).path && listing?["readable"].boolValue == true,
          "logs.list names the log directory")
    let names = (listing?["files"].arrayValue ?? []).compactMap { $0["name"]["text"].stringValue }
    check(names == ["broken.wpilog", "notes.txt", "session.dslog"], "logs.list lists regular files only (\(names))")

    let exported = aiCall(client, "logs.export", ["path": "session.dslog"])
    check(exported?["format"].stringValue == "dslog" && exported?["summary"]["entryCount"].intValue == 5,
          "logs.export summarises a .dslog")
    check(exported?["file"]["name"]["text"].stringValue == "session.dslog" && exported?["untrusted"].boolValue == true,
          "the summary names the file and is marked untrusted")
    let recording = aiCall(client, "logs.export", ["path": "sub/inner.dsrec"])
    check(recording?["format"].stringValue == "dsrec" && recording?["summary"]["recordCount"].intValue == 1,
          "a file in a subdirectory can be exported by relative path")

    let traversal = aiHostDenial(client, "logs.export", ["path": "../secret.dslog"])
    check(traversal == AIDenial(code: .invalidArgument, reason: "path_traversal"), "a path with .. is refused")
    check(aiHostDenial(client, "logs.export", ["path": "missing.dslog"]) == AIDenial(code: .notFound, reason: "no_such_log_file"),
          "a missing file is NOT_FOUND")
    check(aiHostDenial(client, "logs.export", ["path": ""]) == AIDenial(code: .invalidArgument, reason: "invalid_path"),
          "an empty path is refused")
    check(aiHostDenial(client, "logs.export", [:]) == AIDenial(code: .invalidArgument, reason: "path_required"),
          "a missing path is refused")
    if let unsupported = aiHostDenial(client, "logs.export", ["path": "notes.txt"]) {
        check(unsupported.code == .invalidArgument && unsupported.reason == "unsupported_extension"
              && aiData(unsupported, "supported").arrayValue == AILogExport.formats.map(AIJSON.string),
              "an unsupported file type says which types are supported")
    } else {
        check(false, "an unsupported file type is refused")
    }
    if let corrupt = aiHostDenial(client, "logs.export", ["path": "broken.wpilog"]) {
        check(corrupt.code == .corruptFile && corrupt.reason.hasPrefix("truncated_record_header_at_byte_"),
              "a damaged file is CORRUPT_FILE (\(corrupt.code.rawValue): \(corrupt.reason))")
        check(aiData(corrupt, "partialSummary")["recordCount"].intValue == 0
              && aiData(corrupt, "file")["name"]["text"].stringValue == "broken.wpilog",
              "the refusal carries what could be read and the file it refers to")
    } else {
        check(false, "a damaged file is refused without crashing")
    }
    check(client.isConnected && aiCall(client, "policy") != nil, "the session survives every refused export")

    #if !os(Windows)
    // 目录里的符号链接指向目录外：解析之后不在目录内，拒绝
    let outside = aiTempDirectory("ipc-logs-outside")
    defer { try? FileManager.default.removeItem(at: outside) }
    let secret = outside.appendingPathComponent("secret.dslog")
    _ = FileManager.default.createFile(atPath: secret.path, contents: recorder)
    do {
        try FileManager.default.createSymbolicLink(at: logs.appendingPathComponent("link.dslog"), withDestinationURL: secret)
        let escape = aiHostDenial(client, "logs.export", ["path": "link.dslog"])
        check(escape == AIDenial(code: .invalidArgument, reason: "path_outside_log_directory"),
              "a symbolic link out of the log directory is refused (\(String(describing: escape)))")
        let names = (aiCall(client, "logs.list")?["files"].arrayValue ?? []).compactMap { $0["name"]["text"].stringValue }
        check(!names.contains("link.dslog"), "logs.list does not follow symbolic links (\(names))")
    } catch {
        check(false, "a symbolic link is planted for the test (\(error))")
    }
    #endif

    // NT4：宿主挂上机器人侧的客户端之后，nt.* 读的是它
    guard let started = aiStartNT4Server() else {
        check(false, "an NT4 server starts on a loopback port")
        return
    }
    defer { started.server.stop() }
    var options = NT4Client.Options()
    options.subscribeOnConnect = [""]
    let nt4 = NT4Client(options: options)
    do {
        try nt4.connect(host: started.host, port: started.port, policy: AIPolicy.headlessReadOnly)
    } catch {
        check(false, "the NT4 client connects to the test server (\(error))")
        return
    }
    defer { nt4.disconnect() }
    started.server.publish(name: "/SmartDashboard/X", type: "double")
    fixture.host.attachNT4(nt4)
    check(aiSetUntilSeen(started.server, name: "/SmartDashboard/X", value: .double(3.25), client: nt4),
          "the client sees the published value")

    let list = aiCall(client, "nt.list")
    check(list?["connected"].boolValue == true && list?["target"]["verifiedLoopback"].boolValue == true,
          "nt.list reports the connection and its loopback target")
    check((list?["topics"].arrayValue ?? []).contains { $0["name"]["text"].stringValue == "/SmartDashboard/X" },
          "nt.list names the topics")
    let value = aiCall(client, "nt.get", ["topic": "/SmartDashboard/X"])
    check(value?["sample"]["value"]["type"].stringValue == "double" && value?["sample"]["value"]["value"].doubleValue == 3.25,
          "nt.get returns the latest value (\(String(describing: value)))")
    check(value?["sample"]["topic"]["untrusted"].boolValue == true && value?["sample"]["topic"]["text"].stringValue == "/SmartDashboard/X",
          "the topic name in a sample is untrusted data")
    check(aiHostDenial(client, "nt.get", ["topic": "/No/Such/Topic"]) == AIDenial(code: .notFound, reason: "no_value_for_topic"),
          "a topic without a value is NOT_FOUND")
    check(aiHostDenial(client, "nt.get", ["topic": "relative"]) == AIDenial(code: .invalidArgument, reason: "invalid_topic"),
          "a malformed topic name is refused")
    check(aiHostDenial(client, "nt.get", ["topic": ""]) == AIDenial(code: .invalidArgument, reason: "invalid_topic"),
          "a missing topic name is refused")

    // nt.watch：后台持续写值，流里看得到
    let stop = AITestFlag()
    let feeder = Thread {
        var value = 10.0
        while !stop.isSet {
            started.server.set(name: "/SmartDashboard/X", .double(value))
            value += 1
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    feeder.start()
    var watchFrames: [(AIJSON, Bool)] = []
    do {
        _ = try client.stream("nt.watch", params: ["durationMs": 700]) { watchFrames.append(($0, $1)) }
    } catch {
        check(false, "nt.watch streams (\(error))")
    }
    stop.raise()
    let samples = watchFrames.flatMap { $0.0["samples"].arrayValue ?? [] }
    check(samples.count >= 3 && watchFrames.last?.1 == true && watchFrames.dropLast().allSatisfy { !$0.1 },
          "nt.watch delivers value updates (\(samples.count) samples in \(watchFrames.count) frames)")
    check(samples.allSatisfy { $0["topic"]["text"].stringValue == "/SmartDashboard/X" && $0["knownTopic"].boolValue == true },
          "every sample names its topic")
    check(watchFrames.allSatisfy { $0.0["dropped"].intValue == 0 }, "no sample was dropped")

    // 前缀过滤：没有匹配的主题就回一帧空收尾
    var none: [(AIJSON, Bool)] = []
    do {
        _ = try client.stream("nt.watch", params: ["prefix": "/Nothing", "durationMs": 300]) { none.append(($0, $1)) }
    } catch {
        check(false, "nt.watch with a prefix (\(error))")
    }
    check(none.count == 1 && none[0].1 == true && none[0].0["empty"].boolValue == true,
          "a prefix that matches nothing yields one empty final frame")
    check(aiHostDenial(client, "nt.watch", ["prefix": .string(String(repeating: "a", count: 300))])?.reason == "invalid_prefix",
          "an over-long prefix is refused")

    // 机器人侧断开：nt.* 立刻 NOT_CONNECTED
    nt4.disconnect()
    check(aiHostDenial(client, "nt.list") == AIDenial(code: .notConnected, reason: "nt4_not_connected"),
          "nt.list after a disconnect is NOT_CONNECTED")
    let offlineStarted = Date()
    check(aiHostDenial(client, "nt.watch", ["durationMs": 2000]) == AIDenial(code: .notConnected, reason: "nt4_not_connected"),
          "nt.watch after a disconnect is NOT_CONNECTED")
    check(Date().timeIntervalSince(offlineStarted) < 1, "nt.watch after a disconnect fails at once")

    // 流进行到一半机器人侧断开：报错收尾，不拖到时限
    let again = NT4Client(options: options)
    do {
        try again.connect(host: started.host, port: started.port, policy: AIPolicy.headlessReadOnly)
    } catch {
        check(false, "the NT4 client reconnects (\(error))")
        return
    }
    defer { again.disconnect() }
    fixture.host.attachNT4(again)
    started.server.set(name: "/SmartDashboard/X", .double(42))
    let quitter = Thread {
        Thread.sleep(forTimeInterval: 0.3)
        again.disconnect()
    }
    quitter.start()
    let midStarted = Date()
    if case .host(let denial)? = aiClientFailure({ _ = try client.stream("nt.watch", params: ["durationMs": 3000]) { _, _ in } }) {
        check(denial == AIDenial(code: .notConnected, reason: "nt4_not_connected"),
              "a disconnect in the middle of nt.watch ends the stream with NOT_CONNECTED")
    } else {
        check(false, "a disconnect in the middle of nt.watch ends the stream")
    }
    let midElapsed = Date().timeIntervalSince(midStarted)
    check(midElapsed >= 0.25 && midElapsed < 2.5, "the stream does not wait out its duration (\(midElapsed)s)")
}

// MARK: 策略中途收紧与租约守卫

/// 客户端拿到的失败，是不是宿主给的这一条拒绝。失败帧里带不回 missing，所以只比错误码与原因。
private func aiRefused(_ failure: AIIPCClient.Failure?, _ code: AIErrorCode, _ reason: String) -> Bool {
    guard case .host(let denial)? = failure else { return false }
    return denial.code == code && denial.reason == reason
}

/// 人工把宿主的档位切到 Off。收紧总是被接受的。
private func aiCutToOff(_ fixture: AITestHost, file: StaticString = #file, line: UInt = #line) {
    guard case .applied = fixture.authority.humanUpdate(to: .preset(.off), controlActive: false) else {
        check(false, "switching the level to Off is accepted", file: file, line: line)
        return
    }
}

func aiIPCHostPolicyCutTests() {
    // 1. watch 流做到一半人工切到 Off：当场收尾，剩下的帧不再送
    do {
        let fixture = try AITestHost(label: "ipc-cut-watch", audit: true)
        defer { fixture.cleanup() }
        guard aiStart(fixture) else { return }
        let client = fixture.client()
        guard aiConnect(client) else { return }
        defer { client.close() }
        var frames: [(AIJSON, Bool)] = []
        var ended: AIIPCClient.Failure?
        do {
            _ = try client.stream("watch", params: ["count": 5, "intervalMs": 200]) { frame, final in
                frames.append((frame, final))
                if frames.count == 1 { aiCutToOff(fixture) }
            }
        } catch let failure as AIIPCClient.Failure {
            ended = failure
        } catch {
            check(false, "the cut stream ends with a client failure (\(error))")
        }
        check(frames.count > 0 && frames.count < 5 && frames.allSatisfy { !$0.1 },
              "a watch stream stops when the level is cut to Off (\(frames.count) frames arrived, none marked final)")
        check(aiRefused(ended, .deniedByPolicy, "ai_interface_off"),
              "the cut stream ends with DENIED_BY_POLICY ai_interface_off (\(String(describing: ended)))")
        let cuts = fixture.auditRecords().filter { $0.action == "watch" && $0.decision == .denied }
        check(cuts.count == 1 && cuts.first?.errorCode == .deniedByPolicy && cuts.first?.reason == "ai_interface_off",
              "the cut leaves one denied audit record for the stream (\(cuts.count))")

        // 会话还在：切到 Off 之后读请求一律当场被拒，policy 与 schema 照常回答
        for method in ["status", "console.tail", "logs.list", "logs.export", "nt.list", "nt.get"] {
            let params: AIJSON = method == "nt.get" ? ["topic": "/X"] : (method == "logs.export" ? ["path": "x"] : [:])
            check(aiHostDenial(client, method, params)?.reason == "ai_interface_off",
                  "\(method) is refused at once while the level is Off")
        }
        check(aiRefused(aiClientFailure { _ = try client.stream("watch") { _, _ in } }, .deniedByPolicy, "ai_interface_off"),
              "a new watch stream is refused while the level is Off")
        check(aiRefused(aiClientFailure { _ = try client.stream("nt.watch") { _, _ in } }, .deniedByPolicy, "ai_interface_off"),
              "a new nt.watch stream is refused while the level is Off")
        // 机器人侧没挂上、档位是 Off：拒绝来自策略，不是「没连上」。审计里只有一条 denied，
        // 不再是先记 allowed 再记 failed（#171）
        let refusedStart = fixture.auditRecords().filter { $0.action == "nt.watch" }.reversed()
        check(refusedStart.map(\.decision) == [.denied] && refusedStart.first?.errorCode == .deniedByPolicy,
              "an nt.watch stream refused by the policy at start-up leaves exactly one denied audit record (\(refusedStart.map { "\($0.decision.rawValue):\($0.reason ?? "-")" }))")
        let report = aiCall(client, "policy")
        check(report?["configuredLevel"].stringValue == "off" && report?["policy"]["allows"]["attach"].boolValue == false,
              "policy still answers and reports Off")
        check(aiCall(client, "schema")?["protocol"].intValue == 1, "schema still answers while the level is Off")

        // 新连接：握手就回绝，原因里带当前档位
        guard let probe = try? AIRawClient(fixture.endpoint) else {
            check(false, "a raw client connects to the listener")
            return
        }
        let reply = probe.hello(token: fixture.token)
        check(aiDenied(reply, "DENIED_BY_POLICY", "ai_interface_off"), "a new handshake is refused while the level is Off")
        check(reply?["error"]["level"].stringValue == "off", "the refusal names the effective level")
        probe.close()
        // 主会话还开着，所以回绝的那一条放手之后应当只剩它
        check(aiWaitFor { fixture.host.activeSessionCount == 1 }, "the refused handshake does not hold a session slot")
    } catch {
        check(false, "the watch cut case runs to the end (\(error))")
    }

    // 2. nt.watch 流：之后不再有数据时人工切到 Off，也当场收尾，不拖到时限
    do {
        let fixture = try AITestHost(label: "ipc-cut-nt", audit: true)
        defer { fixture.cleanup() }
        guard let started = aiStartNT4Server() else {
            check(false, "an NT4 server starts on a loopback port")
            return
        }
        defer { started.server.stop() }
        var options = NT4Client.Options()
        options.subscribeOnConnect = [""]
        let nt4 = NT4Client(options: options)
        do {
            try nt4.connect(host: started.host, port: started.port, policy: AIPolicy.headlessReadOnly)
        } catch {
            check(false, "the NT4 client connects to the test server (\(error))")
            return
        }
        defer { nt4.disconnect() }
        fixture.host.attachNT4(nt4)
        started.server.publish(name: "/SmartDashboard/X", type: "double")
        guard aiStart(fixture) else { return }
        let client = fixture.client()
        guard aiConnect(client) else { return }
        defer { client.close() }
        check(aiSetUntilSeen(started.server, name: "/SmartDashboard/X", value: .double(3.25), client: nt4),
              "the client sees the published value")

        let cutter = Thread {
            Thread.sleep(forTimeInterval: 0.3)
            aiCutToOff(fixture)
        }
        cutter.start()
        let streamStarted = Date()
        let silent = aiClientFailure { _ = try client.stream("nt.watch", params: ["durationMs": 3000]) { _, _ in } }
        let silentElapsed = Date().timeIntervalSince(streamStarted)
        check(aiRefused(silent, .deniedByPolicy, "ai_interface_off"),
              "a silent nt.watch stream ends with DENIED_BY_POLICY when the level is cut to Off (\(String(describing: silent)))")
        check(silentElapsed >= 0.25 && silentElapsed < 1.5,
              "the cut does not wait out the duration (\(silentElapsed)s)")
        let cuts = fixture.auditRecords().filter { $0.action == "nt.watch" && $0.decision == .denied }
        check(cuts.count == 1 && cuts.first?.reason == "ai_interface_off",
              "the cut leaves one denied audit record for the NT4 stream (\(cuts.count))")

        // 机器人侧还连着，档位已经是 Off：新的流在启动阶段被策略拒掉。这条流没有开始过，
        // 审计里只多一条 denied，不多出 allowed 加 failed 那一对（#171）
        check(aiRefused(aiClientFailure { _ = try client.stream("nt.watch", params: ["durationMs": 2000]) { _, _ in } },
                        .deniedByPolicy, "ai_interface_off"),
              "a new nt.watch stream on a connected NT4 client is refused while the level is Off")
        let streamRecords = fixture.auditRecords().filter { $0.action == "nt.watch" }.reversed()
        check(streamRecords.map(\.decision) == [.allowed, .denied, .denied]
              && streamRecords.last?.errorCode == .deniedByPolicy,
              "after the cut stream, a stream refused at start-up adds one denied record and nothing else (\(streamRecords.map { "\($0.decision.rawValue):\($0.reason ?? "-")" }))")
    } catch {
        check(false, "the nt.watch cut case runs to the end (\(error))")
    }

    // 3. 租约守卫空闲撤权到 Off：请求当场被拒，事件落进审计，policy 报生效档位
    do {
        let clock = AIManualClock()
        var policy = AIPolicy(level: .readOnly)
        policy.guardrails.idleRevokeSeconds = 1
        var timing = AILeaseGuard.Timing()
        timing.idleRevokeTarget = .off
        let fixture = try AITestHost(label: "ipc-idle-off", policy: policy, audit: true,
                                     leaseGuard: AILeaseGuard(policy: policy, clock: clock, timing: timing))
        defer { fixture.cleanup() }
        guard aiStart(fixture) else { return }
        let client = fixture.client()
        guard aiConnect(client) else { return }
        defer { client.close() }
        check(aiCall(client, "status") != nil, "status works before the idle timeout")
        // 放行的请求算活动：离上一次活动 0.6 秒再请求仍然放行，并且空闲计时从这次重新起算
        clock.advance(by: 0.6)
        check(aiCall(client, "status") != nil, "a request 0.6 s after the last activity is allowed")
        clock.advance(by: 0.6)
        check(aiCall(client, "status") != nil,
              "the allowed request restarted the idle timer (1.2 s after the handshake, timeout 1 s)")
        clock.advance(by: 2)
        let refused = aiHostDenial(client, "status")
        check(refused?.code == .deniedByPolicy && refused?.reason == "ai_interface_off",
              "status is refused once the guard has idle-revoked to Off (\(String(describing: refused)))")
        let idle = fixture.auditRecords().filter { $0.action == "lease.event" && $0.reason == "idleRevoked" }
        check(idle.count == 1 && idle.first?.errorCode == .deniedByPolicy
              && idle.first?.parameters["from"].stringValue == "readOnly" && idle.first?.parameters["to"].stringValue == "off",
              "the idle revocation is in the audit log (\(idle.count))")
        let report = aiCall(client, "policy")
        check(report?["configuredLevel"].stringValue == "readOnly" && report?["effectiveLevel"].stringValue == "off"
              && report?["lease"]["idleDowngraded"].boolValue == true,
              "policy reports the configured level, the effective level and the downgrade (\(String(describing: report)))")
        check(aiRefused(aiClientFailure { _ = try client.stream("watch") { _, _ in } }, .deniedByPolicy, "ai_interface_off"),
              "watch is refused while idle-downgraded to Off")
    } catch {
        check(false, "the idle revocation case runs to the end (\(error))")
    }

    // 4. 流进行中空闲撤权：下一拍就停
    do {
        let clock = AIManualClock()
        var policy = AIPolicy(level: .readOnly)
        policy.guardrails.idleRevokeSeconds = 1
        var timing = AILeaseGuard.Timing()
        timing.idleRevokeTarget = .off
        let fixture = try AITestHost(label: "ipc-idle-stream", audit: true,
                                     leaseGuard: AILeaseGuard(policy: policy, clock: clock, timing: timing))
        defer { fixture.cleanup() }
        guard aiStart(fixture) else { return }
        let client = fixture.client()
        guard aiConnect(client) else { return }
        defer { client.close() }
        var frames: [(AIJSON, Bool)] = []
        var ended: AIIPCClient.Failure?
        do {
            _ = try client.stream("watch", params: ["count": 5, "intervalMs": 200]) { frame, final in
                frames.append((frame, final))
                // 流自己每一拍都算活动，所以要多拨一段才真的超过空闲时限
                if frames.count == 1 { clock.advance(by: 2) }
            }
        } catch let failure as AIIPCClient.Failure {
            ended = failure
        } catch {
            check(false, "the idle-cut stream ends with a client failure (\(error))")
        }
        check(frames.count < 5 && frames.allSatisfy { !$0.1 },
              "a watch stream stops when the guard idle-revokes to Off (\(frames.count) frames arrived, none marked final)")
        check(aiRefused(ended, .deniedByPolicy, "ai_interface_off"),
              "the idle-cut stream ends with DENIED_BY_POLICY ai_interface_off (\(String(describing: ended)))")
        check(fixture.auditRecords().contains { $0.action == "lease.event" && $0.reason == "idleRevoked" },
              "the idle revocation that cut the stream is in the audit log")
    } catch {
        check(false, "the idle stream case runs to the end (\(error))")
    }

    // 5. 熔断：策略拒绝喂给租约守卫，窗口内超过阈值就熔断，冷却期内一律 RATE_LIMITED
    do {
        let clock = AIManualClock()
        var timing = AILeaseGuard.Timing()
        timing.breakerThreshold = 5
        timing.breakerCooldown = 30
        let fixture = try AITestHost(label: "ipc-breaker", audit: true,
                                     leaseGuard: AILeaseGuard(policy: AIPolicy(level: .readOnly), clock: clock, timing: timing))
        defer { fixture.cleanup() }
        guard aiStart(fixture) else { return }
        let client = fixture.client()
        guard aiConnect(client) else { return }
        defer { client.close() }
        aiCutToOff(fixture)
        var refused: [AIDenial?] = []
        for _ in 0..<6 { refused.append(aiHostDenial(client, "status")) }
        check(refused.allSatisfy { $0?.code == .deniedByPolicy && $0?.reason == "ai_interface_off" },
              "the first six requests are refused by the policy")
        let trips = fixture.auditRecords().filter { $0.action == "lease.event" && $0.reason == "breakerTripped" }
        check(trips.count == 1 && trips.first?.errorCode == .rateLimited,
              "the sixth refusal trips the breaker and lands in the audit log (\(trips.count))")
        let cooling = aiHostDenial(client, "status")
        check(cooling?.code == .rateLimited && cooling?.reason == "circuit_breaker_cooldown",
              "during the cooldown every request is RATE_LIMITED (\(String(describing: cooling)))")
        check(aiRefused(aiClientFailure { _ = try client.stream("watch") { _, _ in } }, .rateLimited, "circuit_breaker_cooldown"),
              "streams are rate-limited during the cooldown too")
        check(aiHostDenial(client, "nt.list")?.reason == "circuit_breaker_cooldown",
              "NT4 reads without a connection are rate-limited during the cooldown too")
        check(aiRefused(aiClientFailure { _ = try client.stream("nt.watch") { _, _ in } }, .rateLimited, "circuit_breaker_cooldown"),
              "nt.watch is rate-limited during the cooldown too")
        // 熔断冷却期里被拒的流同样只留一条 denied，不先记 allowed（#171）
        let coolingStreams = fixture.auditRecords().filter { $0.action == "nt.watch" }.reversed()
        check(coolingStreams.map(\.decision) == [.denied] && coolingStreams.first?.errorCode == .rateLimited,
              "an nt.watch stream refused by the breaker at start-up leaves exactly one denied audit record (\(coolingStreams.map { "\($0.decision.rawValue):\($0.reason ?? "-")" }))")
        // 冷却期内的拒绝不顺延冷却：过了冷却时长，回答的又是策略
        clock.advance(by: 31)
        let after = aiHostDenial(client, "status")
        check(after?.code == .deniedByPolicy && after?.reason == "ai_interface_off",
              "after the cooldown the policy answers again (\(String(describing: after)))")
        check(fixture.auditRecords().contains { $0.action == "lease.event" && $0.reason == "breakerCooldownEnded" },
              "the end of the cooldown is in the audit log")
        // 半开：冷却后的第一条又被策略拒绝，立刻重新熔断
        let again = aiHostDenial(client, "status")
        check(again?.code == .rateLimited && again?.reason == "circuit_breaker_cooldown",
              "a refusal right after the cooldown trips the breaker again (\(String(describing: again)))")
    } catch {
        check(false, "the breaker case runs to the end (\(error))")
    }

    // 6. 被回绝的握手同样计入熔断
    do {
        var timing = AILeaseGuard.Timing()
        timing.breakerThreshold = 5
        let fixture = try AITestHost(label: "ipc-breaker-hello", audit: true,
                                     leaseGuard: AILeaseGuard(policy: AIPolicy(level: .readOnly), clock: AIManualClock(),
                                                              timing: timing))
        defer { fixture.cleanup() }
        guard aiStart(fixture) else { return }
        aiCutToOff(fixture)
        var replies: [AIJSON?] = []
        for _ in 0..<7 {
            guard let probe = try? AIRawClient(fixture.endpoint) else {
                check(false, "a raw client connects to the listener")
                return
            }
            replies.append(probe.hello(token: fixture.token))
            aiEndSession(fixture, probe)
        }
        check(replies.prefix(6).allSatisfy { aiDenied($0, "DENIED_BY_POLICY", "ai_interface_off") },
              "the first six handshakes are refused by the policy")
        check(aiDenied(replies[6], "RATE_LIMITED", "circuit_breaker_cooldown"), "the seventh handshake hits the breaker")
        check(fixture.auditRecords().contains { $0.action == "lease.event" && $0.reason == "breakerTripped" },
              "the trip caused by handshakes is in the audit log")
    } catch {
        check(false, "the handshake breaker case runs to the end (\(error))")
    }
}
