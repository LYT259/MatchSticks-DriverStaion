import Foundation
import DSCore

// MARK: - 本机 IPC 的协议形状、端点、传输与令牌文件（ADR-0022）
//
// 协议形状是纯内存测试；传输走真实的本机字节流：macOS / Linux 是隔离临时目录里的 Unix Domain Socket，
// Windows 是带随机名字的命名管道。不监听任何网卡，不占任何 TCP / UDP 端口。

func aiRunLocalTransportTests() {
    runTest("aiIPCProtocolShape", aiIPCProtocolShapeTests)
    runTest("aiLocalEndpoint", aiLocalEndpointTests)
    runTest("aiLocalPipeOpenError", aiLocalPipeOpenErrorTests)
    runTest("aiLocalTransportLoopback", aiLocalTransportLoopbackTests)
    runTest("aiTokenFile", aiTokenFileTests)
    runTest("aiListenerStop", aiListenerStopTests)
    #if os(Windows)
    runTest("aiWindowsDacl", aiWindowsDaclTests)
    runTest("aiListenerStopRace", aiListenerStopRaceTests)
    #endif
}

// MARK: 打开命名管道的错误码

/// 客户端打开命名管道失败时怎么归类。数值取自 winerror.h；纯 Swift，三平台都跑得动——
/// 这种错不必等到 Windows 上真撞上才知道（曾经把 ERROR_PIPE_BUSY 记成 233，客户端碰上「实例都忙」就不重试了）。
func aiLocalPipeOpenErrorTests() {
    check(SocketCompat.LocalPipeOpenError.pipeBusy == 231, "ERROR_PIPE_BUSY is 231 in winerror.h")
    check(SocketCompat.LocalPipeOpenError.pipeNotConnected == 233, "ERROR_PIPE_NOT_CONNECTED is 233; it is not ERROR_PIPE_BUSY")
    check(SocketCompat.LocalPipeOpenError.noData == 232 && SocketCompat.LocalPipeOpenError.fileNotFound == 2
          && SocketCompat.LocalPipeOpenError.accessDenied == 5, "ERROR_NO_DATA, ERROR_FILE_NOT_FOUND and ERROR_ACCESS_DENIED have their winerror.h values")
    // 宿主正接着别的连接的那一瞬间，所有实例都忙：必须等一下再试，不能当成硬错误
    check(SocketCompat.LocalPipeOpenError.isTransient(231), "a busy pipe is retried")
    check(SocketCompat.LocalPipeOpenError.isTransient(2) && SocketCompat.LocalPipeOpenError.isTransient(5)
          && SocketCompat.LocalPipeOpenError.isTransient(232) && SocketCompat.LocalPipeOpenError.isTransient(233),
          "a missing, denied, closing or just disconnected pipe is retried too")
    check(!SocketCompat.LocalPipeOpenError.isTransient(3) && !SocketCompat.LocalPipeOpenError.isTransient(87)
          && !SocketCompat.LocalPipeOpenError.isTransient(0), "an unrelated error is not retried")
    check(SocketCompat.LocalPipeOpenError.outcome(afterRetries: 2) == .hostNotRunning,
          "a name that never appears means the host is not running")
    check(SocketCompat.LocalPipeOpenError.outcome(afterRetries: 231) == .refused, "a pipe that stays busy is a refusal")
    check(SocketCompat.LocalPipeOpenError.outcome(afterRetries: 233) == .refused
          && SocketCompat.LocalPipeOpenError.outcome(afterRetries: 232) == .refused,
          "a pipe that stays disconnected or closing is a refusal")
    check(SocketCompat.LocalPipeOpenError.outcome(afterRetries: 5) == .system
          && SocketCompat.LocalPipeOpenError.outcome(afterRetries: 87) == .system,
          "a denied open and anything else stay a system error")
}

func aiPosixPermissions(_ url: URL) -> Int? {
    #if !os(Windows)
    return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
    #else
    return nil
    #endif
}

func aiMakeDirectory(_ url: URL, permissions: Int = 0o700) {
    #if os(Windows)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    #else
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                             attributes: [.posixPermissions: permissions])
    #endif
}

/// Unix 域套接字路径有硬上限（macOS 104 字节、Linux 108 字节），系统临时目录（macOS 上是 /var/folders/…）
/// 放不下，传输测试改用 /tmp 下的短路径。目录必须是这次新建的：已经存在就当失败，不往别人的目录里放套接字。
func aiShortTempDirectory(_ label: String) -> URL? {
    #if os(Windows)
    return nil
    #else
    let url = URL(fileURLWithPath: "/tmp/msds-ai-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    } catch {
        return nil
    }
    #endif
}

// MARK: 协议形状

/// 内存里的字节流：按写进来的先后交出去，每次 read 最多交一个读块（65_536 字节，与真实传输同量级）。
/// 没有数据时返回 -1（到时间）。只给按行分帧的用例用，读块怎么切由用例喂的字节决定。
final class AIInMemoryStream: AILocalStream {
    private var pending: [UInt8] = []

    func feed(_ bytes: [UInt8]) { pending.append(contentsOf: bytes) }

    /// 丢掉还没交出去的字节。被拒的行之后调用方本该断开；这里用它把「缓冲清空了吗」和
    /// 「流里还剩多少」分开验
    func discardPending() { pending.removeAll() }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, timeoutMs: Int) -> Int {
        let got = min(count, 65_536, pending.count)
        guard got > 0 else { return -1 }
        let target = buffer.assumingMemoryBound(to: UInt8.self)
        for index in 0..<got { target[index] = pending[index] }
        pending.removeFirst(got)
        return got
    }

    func write(_ data: Data, timeoutMs: Int) -> Bool { true }
    var peerDescription: String { "in-memory test stream" }
    func close() {}
}

func aiIPCProtocolShapeTests() {
    check(AIConstantTime.equal([1, 2, 3], [1, 2, 3]), "equal byte strings compare equal")
    check(!AIConstantTime.equal([1, 2, 3], [1, 2, 4]), "a difference in the last byte is found")
    check(!AIConstantTime.equal([1, 2, 3], [1, 2]), "different lengths never compare equal")
    check(AIConstantTime.equal([], []), "two empty strings compare equal")

    // 方法集：前十个是只读方法，其后是控制类方法（ADR-0023）；永久不存在的方法各种写法都取不到
    let names = AIIPC.methodNames
    check(Array(names.prefix(10)) == ["schema", "policy", "status", "watch", "nt.list", "nt.get", "nt.watch", "console.tail", "logs.list", "logs.export"],
          "the method table starts with the ten read-only methods (\(names))")
    check(AIIPC.protocolVersion == 1 && AIIPC.tokenByteCount == 32, "protocol version 1 with a 256-bit token")
    check(AIIPC.permanentlyAbsentMethodsStayAbsent, "no permanently absent method resolves")
    for absent in AIPolicy.permanentlyAbsentMethods {
        check(AIIPC.method(named: absent) == nil, "\(absent) is not a method")
    }
    check(!names.contains { $0.contains("reset") || $0.contains("reboot") || $0.contains("restart") || $0.contains("approval") },
          "no method name hints at an e-stop reset, a maintenance action or an approval")
    check(AIIPC.methods.filter { $0.streaming }.map(\.name) == ["watch", "nt.watch", "run.step"], "the two watch methods and run.step stream")
    check(AIIPC.methods.filter { $0.readKind != nil }.map(\.name) == ["status", "watch", "console.tail", "logs.list", "logs.export"],
          "the data reads are the ones that name a permission kind")

    // schema 自描述
    let schema = AIIPC.schemaJSON(limits: ["maximumLineBytes": .int(1024)])
    check(schema["protocol"].intValue == 1 && schema["ceiling"].stringValue == "sim-only", "schema reports the protocol and its ceiling")
    check(schema["absent"]["methods"].arrayValue?.count == AIPolicy.permanentlyAbsentMethods.count, "schema lists the absent methods")
    check(schema["absent"]["statement"].stringValue?.contains("no method to reset the e-stop") == true,
          "schema states in words that the e-stop reset does not exist")
    check(schema["errorCodes"].arrayValue?.count == AIErrorCode.allCases.count, "schema lists every error code with its exit code")
    check(schema["untrustedData"]["shape"]["untrusted"].boolValue == true, "schema shows the untrusted-data wrapper")
    check((try? AIJSON.decode(AIJSON.encodeToString(schema))) == schema, "schema round-trips through the JSON codec")

    // 请求帧
    func request(_ json: AIJSON) -> AIIPCRequest? { AIIPCRequest(json: json) }
    check(request(["id": 1, "method": "status"])?.params == [:], "a request without params gets an empty object")
    check(request(["id": "abc", "method": "nt.get", "params": .object(["topic": "/X"])])?.method == "nt.get", "string ids are accepted")
    check(request(["id": 1, "method": "status"])?.json["params"].objectValue?.isEmpty == true, "a request serialises back")
    check(request(["method": "status"]) == nil, "a request without an id is rejected")
    check(request(["id": .array([1]), "method": "status"]) == nil, "an array id is rejected")
    check(request(["id": .object(["a": 1]), "method": "status"]) == nil, "an object id is rejected")
    check(request(["id": 1.5, "method": "status"]) == nil, "a non-integer id is rejected")
    check(request(["id": 1, "method": "Status"]) == nil, "method names are case sensitive")
    check(request(["id": 1, "method": "status "]) == nil, "method names cannot contain whitespace")
    check(request(["id": 1, "method": "estop reset"]) == nil, "a method name with a space is rejected")
    check(request(["id": 1, "method": "estop-reset"]) == nil, "a hyphen is not a method-name character")
    check(request(["id": 1, "method": ""]) == nil, "an empty method name is rejected")
    check(request(["id": 1, "method": .string(String(repeating: "a", count: 40))]) == nil, "an over-long method name is rejected")
    check(request(["id": 1, "method": "status", "params": .array([1, 2])]) == nil, "params must be an object")
    check(request(["id": .string(String(repeating: "x", count: 200)), "method": "status"]) == nil, "an over-long string id is rejected")
    check(request(["id": 1, "method": "policy_set"]) != nil, "policy_set is a fine name lexically; the host has to refuse it")

    // 响应帧
    func response(_ json: AIJSON) -> AIIPCResponse? { AIIPCResponse(json: json) }
    let ok = response(["id": 7, "ok": true, "result": .object(["a": 1]), "final": true])
    check(ok?.ok == true && ok?.result["a"].intValue == 1 && ok?.final == true && ok?.json["id"].intValue == 7, "a success response parses")
    check(response(["id": 7, "ok": true, "final": true]) == nil, "a success response must carry a result object")
    check(response(["id": 7, "ok": true, "result": .array([1]), "final": true]) == nil, "a result must be an object")
    check(response(["id": 7, "final": true]) == nil, "a response must say ok or not")
    let failure = response(["id": 7, "ok": false, "error": .object(["code": "NOT_CONNECTED", "message": "nt4_not_connected"]), "final": true])
    check(failure?.ok == false && failure?.errorCode == .notConnected
          && failure?.denial == AIDenial(code: .notConnected, reason: "nt4_not_connected"), "an error response parses into a denial")
    check(response(["id": 7, "ok": false, "final": true]) == nil, "an error response must carry an error object")
    check(response(["id": 7, "ok": false, "error": .object(["code": "NOT_A_CODE", "message": "x"]), "final": true]) == nil, "an unknown error code is rejected")
    check(response(["id": 7, "ok": false, "error": .object(["message": "x"]), "final": true]) == nil, "an error response must carry a code")

    // 握手帧
    let token = Array(UInt8(0)...UInt8(31))
    let hello = AIIPC.Hello.frame(token: token, id: .int(0), client: "msds-ai-cli", clientVersion: "0.1.0")
    check(hello["v"].intValue == 1 && hello["method"].stringValue == "hello", "the hello frame carries the version")
    check(hello["params"]["token"].stringValue == Data(token).base64EncodedString(), "the token travels as base64")
    let parsed = (try? AIJSON.decode(AIJSON.encodeToString(hello))).flatMap { AIIPC.Hello(json: $0) }
    check(parsed?.version == 1 && parsed?.token == token && parsed?.client == "msds-ai-cli", "the hello frame round-trips")
    check(AIIPC.Hello(json: ["v": 1, "id": 0, "method": "hello", "params": .object(["token": .string(Data(token).base64EncodedString())])])?.client == "",
          "client and clientVersion are optional")
    check(AIIPC.Hello(json: ["v": 1, "id": 0, "method": "hello", "params": .object(["token": "not base64!"])])?.token == nil,
          "a token that is not base64 reads as nil")
    check(AIIPC.Hello(json: ["v": 1, "id": 0, "method": "hello", "params": .object(["token": .string(Data([1, 2, 3]).base64EncodedString())])])?.token == nil,
          "a token of the wrong length reads as nil")
    check(AIIPC.Hello(json: ["v": 1, "id": 0, "method": "hello", "params": .object(["token": ""])])?.token == nil, "an empty token reads as nil")
    check(AIIPC.Hello(json: ["v": 1, "id": 0, "method": "hello", "params": .array([1])]) == nil, "hello params must be an object")
    check(AIIPC.Hello(json: ["v": 1, "id": .array(["x"]), "method": "hello", "params": AIJSON.object([:])]) == nil, "an array id is rejected")
    check(AIIPC.Hello(json: ["id": 0, "method": "status", "params": AIJSON.object([:])]) == nil, "anything but hello is not a handshake")
    check(AIIPC.Hello(json: ["v": 1, "id": 0, "method": "hello", "params": .object(["token": .string(String(repeating: "A", count: 200))])])?.token == nil,
          "an over-long token string reads as nil without decoding it")

    // 命名管道与私有文件的 ACL 的字节布局（纯 Swift 生成，三平台都能解析）。
    // 自相对描述符的头是定长的 20 字节，四个字段都是 32 位偏移；Dacl 在偏移 16（winnt.h 的 SECURITY_DESCRIPTOR_RELATIVE）
    let sid: [UInt8] = [1, 2, 0, 0, 0, 0, 0, 5, 0x15, 0, 0, 0, 1, 0, 0, 0]
    guard let descriptor = SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: sid) else {
        check(false, "a descriptor is built for a valid SID")
        return
    }
    func le16(_ bytes: [UInt8], _ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
    func le32(_ bytes: [UInt8], _ at: Int) -> Int { le16(bytes, at) | le16(bytes, at + 2) << 16 }
    check(descriptor.count == 52 && descriptor[0] == 1 && descriptor[1] == 0, "self-relative descriptor, revision 1 (\(descriptor.count) bytes)")
    check(le16(descriptor, 2) == 0x8004, "control = SE_DACL_PRESENT | SE_SELF_RELATIVE")
    check(le32(descriptor, 4) == 0 && le32(descriptor, 8) == 0 && le32(descriptor, 12) == 0,
          "no owner, group or SACL offsets")
    check(le32(descriptor, 16) == 20, "the Dacl offset field sits at 16 and points at 20: the header is 20 bytes, not 40")
    check(descriptor[20] == 2 && descriptor[21] == 0 && le16(descriptor, 22) == 32 && le16(descriptor, 24) == 1
          && le16(descriptor, 26) == 0, "ACL revision 2, size 32, one ACE")
    check(descriptor[28] == 0 && descriptor[29] == 0 && le16(descriptor, 30) == 24, "one ACCESS_ALLOWED_ACE of size 24 with no flags")
    check(le32(descriptor, 32) == 0x1000_0000, "the ACE grants GENERIC_ALL")
    check(Array(descriptor[36...]) == sid, "the ACE names exactly the given SID and nothing else")
    check(SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: []) == nil, "an empty SID is rejected")
    check(SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: [2, 2, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0]) == nil, "only revision 1 SIDs are accepted")
    check(SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: [1, 2, 0, 0, 0, 0, 0, 5]) == nil, "a truncated SID is rejected")
    check(SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: [1, 16, 0, 0, 0, 0, 0, 5] + [UInt8](repeating: 0, count: 64)) == nil,
          "more than 15 sub-authorities is rejected")
    // 子权限多一个：ACE 与 ACL 跟着变长，其余布局不变
    let wider: [UInt8] = [1, 3, 0, 0, 0, 0, 0, 5, 0x15, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0]
    if let longer = SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: wider) {
        check(longer.count == 56 && le32(longer, 16) == 20 && le16(longer, 22) == 36 && le16(longer, 30) == 28
              && Array(longer.suffix(20)) == wider,
              "the ACE and ACL sizes follow the SID length (\(longer.count) bytes)")
    } else {
        check(false, "a three-sub-authority SID is accepted")
    }
    check(SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: sid + [0, 0, 0, 0]) == nil,
          "bytes beyond the declared sub-authority count are rejected")
    // 不继承：只多一个控制位 SE_DACL_PROTECTED，布局不变
    if let guarded = SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: sid, protectFromInheritance: true) {
        check(le16(guarded, 2) == 0x9004 && Array(guarded.dropFirst(4)) == Array(descriptor.dropFirst(4)),
              "protectFromInheritance only adds SE_DACL_PROTECTED")
    } else {
        check(false, "a protected descriptor is built for a valid SID")
    }

    // 按行分帧的上限（#178）。读块有 65_536 字节，超限的那一行常常是带着换行符一起进来的：
    // 找到换行符就返回的话，上限管不住它
    func filler(_ count: Int) -> [UInt8] { [UInt8](repeating: 0x61, count: count) }
    var wire = AIInMemoryStream()
    wire.feed(filler(1024) + [0x0A])
    check(AILineFramer(stream: wire, maximumLineBytes: 1024).readLine(timeoutMs: 1_000) == .line(Data(filler(1024))),
          "a line exactly at the limit is returned when its newline arrives with it")
    wire = AIInMemoryStream()
    wire.feed(filler(1025) + [0x0A])
    check(AILineFramer(stream: wire, maximumLineBytes: 1024).readLine(timeoutMs: 1_000) == .tooLarge(limit: 1024),
          "one byte over the limit is refused even when the newline arrives with it")
    wire = AIInMemoryStream()
    wire.feed(filler(600))
    let crossing = AILineFramer(stream: wire, maximumLineBytes: 1024)
    check(crossing.readLine(timeoutMs: 5) == .timedOut, "an unterminated partial line under the limit waits")
    wire.feed(filler(500) + [0x0A])
    check(crossing.readLine(timeoutMs: 1_000) == .tooLarge(limit: 1024),
          "a line that crosses the limit in a later read is refused")
    wire.feed([UInt8]("ok".utf8) + [0x0A])
    check(crossing.readLine(timeoutMs: 1_000) == .line(Data("ok".utf8)),
          "a refused line leaves nothing behind in the buffer")

    // 正好等于上限的一行，换行符晚到一个读块（#180）。写入侧放行它，读侧不能因为换行符分两次到就拒
    wire = AIInMemoryStream()
    wire.feed(filler(1024))
    let waiting = AILineFramer(stream: wire, maximumLineBytes: 1024)
    check(waiting.readLine(timeoutMs: 5) == .timedOut,
          "a partial line exactly at the limit keeps waiting for its newline")
    wire.feed([0x0A])
    check(waiting.readLine(timeoutMs: 1_000) == .line(Data(filler(1024))),
          "the newline arriving in a later read completes the line")
    // 默认上限正好是整数个读块：一次写入也会撞上换行符晚到这一步
    let limit = AIIPC.defaultMaximumLineBytes
    wire = AIInMemoryStream()
    wire.feed(filler(limit) + [0x0A])
    check(AILineFramer(stream: wire).readLine(timeoutMs: 5_000) == .line(Data(filler(limit))),
          "at the default limit a line exactly at the limit is returned with its newline")
    wire = AIInMemoryStream()
    wire.feed(filler(limit + 1) + [0x0A])
    check(AILineFramer(stream: wire).readLine(timeoutMs: 5_000) == .tooLarge(limit: limit),
          "one byte past the default limit is refused, newline or not")
    // 没有换行符的洪水：过了上限照旧拒，缓冲清空
    wire = AIInMemoryStream()
    wire.feed(filler(limit + 1))
    let flooded = AILineFramer(stream: wire)
    check(flooded.readLine(timeoutMs: 5_000) == .tooLarge(limit: limit),
          "an unterminated flood past the default limit is refused")
    wire.discardPending()
    wire.feed([UInt8]("ok".utf8) + [0x0A])
    check(flooded.readLine(timeoutMs: 1_000) == .line(Data("ok".utf8)),
          "the refused flood leaves nothing behind in the buffer")
    // 上限上再来的不是换行符：拒
    wire = AIInMemoryStream()
    wire.feed(filler(1024))
    let edge = AILineFramer(stream: wire, maximumLineBytes: 1024)
    check(edge.readLine(timeoutMs: 5) == .timedOut, "a partial line at the limit waits")
    wire.feed([0x62, 0x0A])
    check(edge.readLine(timeoutMs: 1_000) == .tooLarge(limit: 1024),
          "one more byte after a partial line at the limit is refused")
}

// MARK: 端点

private func aiEndpointDefect(_ address: String) -> AILocalEndpoint.Defect? {
    do {
        try AILocalEndpoint(address: address).validated()
        return nil
    } catch let defect as AILocalEndpoint.Defect {
        return defect
    } catch {
        return .empty
    }
}

func aiLocalEndpointTests() {
    #if os(Windows)
    let override = AILocalEndpoint.pipeEnvironment
    check(AILocalEndpoint.default(environment: { $0 == override ? "\\\\.\\pipe\\MatchSticks-Test" : nil }).address == "\\\\.\\pipe\\MatchSticks-Test",
          "the pipe name comes from the environment override")
    check(AILocalEndpoint.default(environment: { _ in nil }).address == AILocalEndpoint.defaultPipeName, "the default pipe name is used otherwise")
    check(AILocalEndpoint.default(environment: { $0 == override ? "" : nil }).address == AILocalEndpoint.defaultPipeName, "an empty override is ignored")
    check(aiEndpointDefect("") == .empty, "an empty endpoint is rejected")
    check(aiEndpointDefect("relative\\\\name") == .notAPipeName, "a name outside the pipe namespace is rejected")
    check(aiEndpointDefect("\\\\.\\pipe\\") == .notAPipeName, "the bare pipe namespace is rejected")
    check(aiEndpointDefect("\\\\.\\pipe\\x\u{0}") == .containsNUL, "a NUL in the name is rejected")
    check(aiEndpointDefect("\\\\.\\pipe\\" + String(repeating: "x", count: 300)) == .notAPipeName, "an over-long pipe name is rejected")
    check(aiEndpointDefect("\\\\.\\pipe\\MatchSticks-AI") == nil, "a well-formed pipe name is accepted")
    let endpoint = AILocalEndpoint(address: AILocalEndpoint.defaultPipeName)
    check(endpoint.tokenFilePath(environment: { $0 == AILocalEndpoint.tokenEnvironment ? "C:\\t\\token" : nil }) == "C:\\t\\token",
          "the token file location can be overridden")
    // %LOCALAPPDATA% 里是普通的单反斜杠路径
    let local = endpoint.tokenFilePath(environment: { $0 == "LOCALAPPDATA" ? "C:\\Users\\u\\AppData\\Local" : nil })
    check(local == "C:\\Users\\u\\AppData\\Local\\MatchSticks-DriverStation\\ai-cli.token",
          "the default token file lives under LOCALAPPDATA (\(local))")
    #else
    func environment(_ key: String, _ value: String?) -> (String) -> String? { { $0 == key ? value : nil } }
    let directoryKey = AILocalEndpoint.directoryEnvironment
    let fromDirectory = AILocalEndpoint.default(environment: environment(directoryKey, "/base/./x/../ipc"), userID: 501)
    check(fromDirectory.address == "/base/ipc/ai-cli.sock", "the directory override wins and is normalised (\(fromDirectory.address))")
    let fromRuntime = AILocalEndpoint.default(environment: environment("XDG_RUNTIME_DIR", "/run/user/501"), userID: 501)
    check(fromRuntime.address == "/run/user/501/matchsticks-ds/ai-cli.sock", "XDG_RUNTIME_DIR is the second choice (\(fromRuntime.address))")
    let fallback = AILocalEndpoint.default(environment: { _ in nil }, userID: 501)
    check(fallback.address == "/tmp/matchsticks-ds-ai-ipc-501/ai-cli.sock", "the fallback is a per-user directory under /tmp (\(fallback.address))")
    check(AILocalEndpoint.default(environment: environment("XDG_RUNTIME_DIR", "relative"), userID: 501).address == fallback.address,
          "a relative XDG_RUNTIME_DIR is ignored")
    check(AILocalEndpoint.default(environment: environment(directoryKey, ""), userID: 501).address == fallback.address, "an empty override is ignored")
    check(fromDirectory.tokenFilePath(environment: { _ in nil }) == "/base/ipc/ai-cli.token", "the token file sits next to the socket")
    check(fromDirectory.tokenFilePath(environment: environment(AILocalEndpoint.tokenEnvironment, "/elsewhere/token")) == "/elsewhere/token",
          "the token file location can be overridden")
    check(fromDirectory.directory == "/base/ipc" && fallback.directory == "/tmp/matchsticks-ds-ai-ipc-501", "the socket directory is derived")

    check(aiEndpointDefect("") == .empty, "an empty endpoint is rejected")
    check(aiEndpointDefect("relative/ai-cli.sock") == .relativePath, "a relative path is rejected")
    check(aiEndpointDefect("/a/../b/ai-cli.sock") == .dottedPathComponent, ".. in a path is rejected")
    check(aiEndpointDefect("/a/./ai-cli.sock") == .dottedPathComponent, ". in a path is rejected")
    check(aiEndpointDefect("/a/b/") == .dottedPathComponent, "a trailing slash is rejected")
    check(aiEndpointDefect("/a/b\u{0}") == .containsNUL, "a NUL in the path is rejected")
    if case .tooLong(let limit)? = aiEndpointDefect("/" + String(repeating: "x", count: 200)) {
        check(limit > 0 && limit < 200, "a path past sun_path capacity is rejected with the limit (\(limit))")
    } else {
        check(false, "an over-long path is rejected")
    }
    check(aiEndpointDefect("/tmp/x/ai-cli.sock") == nil, "an ordinary absolute path is accepted")
    check(aiEndpointDefect(String(repeating: "/x", count: 40) + "/ai-cli.sock") == nil, "a long but legal path is accepted")
    #endif
}

// MARK: 传输回环

func aiDialFailure(_ endpoint: AILocalEndpoint) -> AILocalDialer.Failure? {
    do {
        let stream = try AILocalDialer.connect(to: endpoint, timeoutMs: 2000)
        stream.close()
        return nil
    } catch let failure as AILocalDialer.Failure {
        return failure
    } catch {
        return .system("unexpected")
    }
}

private func aiListenerFailure(_ endpoint: AILocalEndpoint) -> AILocalListener.Failure? {
    do {
        let listener = try AILocalListener(endpoint: endpoint)
        listener.stop()
        return nil
    } catch let failure as AILocalListener.Failure {
        return failure
    } catch {
        return .system("unexpected")
    }
}

/// 跨线程递一个 JSON（接受线程收到的帧交回测试线程）。
/// 一个值、一把锁：线程里算出来的结果交给等它的那个线程。线程里不去改外面捕获的变量。
final class AITestCell<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?
    func store(_ value: Value) { lock.lock(); stored = value; lock.unlock() }
    func load() -> Value? { lock.lock(); defer { lock.unlock() }; return stored }
}

final class AITestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AIJSON?
    func store(_ json: AIJSON?) {
        lock.lock()
        value = json
        lock.unlock()
    }
    func load() -> AIJSON? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 后台接受一条连接，读一行，回一行带对端描述的应答；做完发信号。
private func aiStartEchoServer(_ listener: AILocalListener, received: AITestBox, done: DispatchSemaphore) {
    Thread.detachNewThread {
        let accepted = (try? listener.accept(timeoutMs: 3000)) ?? .none
        if case .stream(let stream) = accepted {
            let framer = AILineFramer(stream: stream)
            if case .line(let data) = framer.readLine(timeoutMs: 2000) {
                received.store(try? AIJSON.decode(data))
            }
            _ = framer.writeLine(Data(AIJSON.encodeToString(["pong": true, "peer": .string(stream.peerDescription)]).utf8), timeoutMs: 2000)
            stream.close()
        }
        done.signal()
    }
}

func aiLocalTransportLoopbackTests() {
    #if os(Windows)
    let endpoint = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Test-\(UUID().uuidString)")
    let cleanup: () -> Void = {}
    #else
    guard let root = aiShortTempDirectory("ipc-transport") else {
        check(false, "a short-lived directory for the socket test is created")
        return
    }
    let cleanup = { try? FileManager.default.removeItem(at: root) }
    let endpoint = AILocalEndpoint(address: root.path + "/ipc/ai-cli.sock")
    check(endpoint.address.utf8.count < SocketCompat.LocalSocket.pathCapacity,
          "the test socket path fits sun_path (\(endpoint.address.utf8.count) bytes)")
    #endif
    defer { cleanup() }

    check(aiDialFailure(endpoint) == .hostNotRunning, "dialling without a listener reports that the host is not running")

    guard let listener = try? AILocalListener(endpoint: endpoint) else {
        check(false, "a listener binds a fresh endpoint")
        return
    }
    check(listener.isListening, "the listener reports that it is listening")
    #if !os(Windows)
    let socketURL = URL(fileURLWithPath: endpoint.address)
    check(aiPosixPermissions(URL(fileURLWithPath: endpoint.directory)) == 0o700,
          "the endpoint directory is created 0700 (\(String(aiPosixPermissions(URL(fileURLWithPath: endpoint.directory)) ?? 0, radix: 8)))")
    check(aiPosixPermissions(socketURL) == 0o600, "the socket file is 0600 (\(String(aiPosixPermissions(socketURL) ?? 0, radix: 8)))")
    check(!AISafePath.isSymbolicLink(socketURL), "the socket is not a link")
    #endif

    // 一个线程接受，主线程连上来，按行一问一答
    let received = AITestBox()
    let echoDone = DispatchSemaphore(value: 0)
    aiStartEchoServer(listener, received: received, done: echoDone)
    let stream: AILocalStream
    do {
        stream = try AILocalDialer.connect(to: endpoint, timeoutMs: 3000)
    } catch {
        check(false, "the dialler reaches the listener (\(error))")
        listener.stop()
        return
    }
    // 连接刚建立、回显服务端还在等它的第一行：这几帧必须在写出之前就被拦下。
    // 真写出去了，服务端读到的第一行就不是 ping，下面「服务端读到的就是发出去的那一行」会跟着失败。
    // 放在对端已经关闭之后再验是不行的：那时写失败也返回 false，实现错了照样通过。
    let small = AILineFramer(stream: stream, maximumLineBytes: 2048)
    // 这里要的是真带换行字节的帧：JSON 编码会把字符串里的换行转义成两个字符，编出来的帧里没有 0x0A
    check(small.writeLine(Data("{\"nl\":\"a\nb\"}".utf8), timeoutMs: 100) == false,
          "a frame with a newline inside is never written")
    check(small.writeLine(AIJSON.encodeLine(["already": "a line"]), timeoutMs: 100) == false,
          "a frame that already ends with a newline is not written twice")
    check(small.writeLine(Data(repeating: 0x20, count: 4096), timeoutMs: 100) == false, "a frame over the line limit is never written")
    check(AILineFramer(stream: stream, maximumLineBytes: 16).maximumLineBytes == 1024, "the line limit never drops below 1 KiB")

    let framer = AILineFramer(stream: stream)
    check(framer.writeLine(Data(AIJSON.encodeToString(["ping": 1]).utf8), timeoutMs: 2000), "a line is written")
    var pong: AIJSON?
    if case .line(let data) = framer.readLine(timeoutMs: 2000) { pong = try? AIJSON.decode(data) }
    check(pong?["pong"].boolValue == true && (pong?["peer"].stringValue?.isEmpty == false),
          "a line comes back with the peer description (\(String(describing: pong)))")
    check(received.load()?["ping"].intValue == 1, "the server read the line that was sent, and nothing before it")
    check(echoDone.wait(timeout: .now() + 5) == .success, "the echo server finishes")
    check(framer.readLine(timeoutMs: 1_000) == .closed, "a closed peer reads as closed")
    stream.close()
    stream.close()
    check(framer.readLine(timeoutMs: 100) == .failed, "reading a stream that was closed on this side is a hard error")

    // 同一端点不能有两个监听器
    if case .endpointOccupied(let reason)? = aiListenerFailure(endpoint) {
        let expected = reason == "host_already_listening" || reason == "pipe_name_in_use_or_access_denied"
        check(expected, "a second listener on the same endpoint is refused (\(reason))")
    } else {
        check(false, "a second listener on the same endpoint is refused")
    }

    listener.stop()
    listener.stop()
    check(!listener.isListening, "stop() is idempotent")
    #if !os(Windows)
    check(!FileManager.default.fileExists(atPath: endpoint.address), "stop() removes the socket file")
    #endif
    check(aiDialFailure(endpoint) == .hostNotRunning, "after stop() the endpoint is gone")

    #if !os(Windows)
    // 目录已经存在但权限过宽：拒绝，也不替调用方改权限
    let wide = root.appendingPathComponent("wide", isDirectory: true)
    aiMakeDirectory(wide, permissions: 0o755)
    let wideEndpoint = AILocalEndpoint(address: wide.path + "/ai-cli.sock")
    if case .directoryUntrusted(let reason)? = aiListenerFailure(wideEndpoint) {
        check(reason.hasPrefix("permissions_"), "a world-accessible directory is refused (\(reason))")
    } else {
        check(false, "a 0755 directory is refused")
    }
    check(aiPosixPermissions(wide) == 0o755, "the caller's directory permissions are left alone")
    check(!FileManager.default.fileExists(atPath: wideEndpoint.address), "nothing is created inside the refused directory")

    // 端点是符号链接：不清理、不连接
    let linked = root.appendingPathComponent("linked", isDirectory: true)
    aiMakeDirectory(linked)
    let elsewhere = root.appendingPathComponent("elsewhere.sock")
    let linkURL = linked.appendingPathComponent("ai-cli.sock")
    try? FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: elsewhere)
    let linkedEndpoint = AILocalEndpoint(address: linked.path + "/ai-cli.sock")
    check(aiListenerFailure(linkedEndpoint) == .endpointIsSymlink(linkedEndpoint.address), "a symbolic link at the endpoint is refused")
    check(AISafePath.isSymbolicLink(linkURL), "the symbolic link is left in place")
    check(aiDialFailure(linkedEndpoint) == .endpointUntrusted("symbolic_link"), "the dialler refuses a symbolic link endpoint")
    try? FileManager.default.removeItem(at: linkURL)

    // 端点被普通文件占着：不删别人的文件
    let taken = root.appendingPathComponent("taken", isDirectory: true)
    aiMakeDirectory(taken)
    let takenFile = taken.appendingPathComponent("ai-cli.sock")
    try? Data("keep me".utf8).write(to: takenFile)
    let takenEndpoint = AILocalEndpoint(address: takenFile.path)
    if case .endpointOccupied(let reason)? = aiListenerFailure(takenEndpoint) {
        check(reason == "path_taken_by_non_socket", "a regular file at the endpoint is refused (\(reason))")
    } else {
        check(false, "a regular file at the endpoint is refused")
    }
    check((try? Data(contentsOf: takenFile)) == Data("keep me".utf8), "the file is untouched")

    // 上次没清干净的旧套接字：确认没人监听之后才清掉
    let stale = root.appendingPathComponent("stale", isDirectory: true)
    aiMakeDirectory(stale)
    let stalePath = stale.path + "/ai-cli.sock"
    let leftover = SocketCompat.LocalSocket.streamSocket()
    let staleAddress = SocketCompat.LocalSocket.address(path: stalePath)
    if leftover >= 0, let planted = staleAddress {
        var bound = planted
        check(SocketCompat.LocalSocket.bindSocket(leftover, localAddress: &bound) == 0, "a stale socket can be planted for the test")
        SocketCompat.closeSocket(leftover)
        if let revived = try? AILocalListener(endpoint: AILocalEndpoint(address: stalePath)) {
            check(FileManager.default.fileExists(atPath: stalePath) && revived.isListening, "the stale socket is replaced by a live one")
            revived.stop()
        } else {
            check(false, "a stale socket is cleaned and the endpoint binds")
        }
        check(!FileManager.default.fileExists(atPath: stalePath), "stop() removes the revived socket")
    } else {
        check(false, "a stale socket path is addressable")
    }

    // 活着的监听器旁边放一个指向它的别名：客户端不跟符号链接
    let livePath = root.path + "/live/ai-cli.sock"
    if let live = try? AILocalListener(endpoint: AILocalEndpoint(address: livePath)) {
        let alias = root.path + "/live/alias.sock"
        try? FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: livePath)
        check(aiDialFailure(AILocalEndpoint(address: alias)) == .endpointUntrusted("symbolic_link"),
              "the dialler refuses an alias that points at a live socket")
        live.stop()
    } else {
        check(false, "a listener binds for the alias test")
    }
    // 监听器销毁时自己收拾端点
    do {
        let ephemeral = AILocalEndpoint(address: root.path + "/ephemeral/ai-cli.sock")
        var temporary: AILocalListener? = try AILocalListener(endpoint: ephemeral)
        check(FileManager.default.fileExists(atPath: ephemeral.address), "the ephemeral listener created its socket")
        check(temporary?.isListening == true, "the ephemeral listener is listening")
        temporary = nil
        check(!FileManager.default.fileExists(atPath: ephemeral.address), "a deinitialised listener removes its socket")
    } catch {
        check(false, "an ephemeral listener binds (\(error))")
    }
    #endif
}

// MARK: stop() 之后的 accept()

/// stop() 之后，还没看到它的接收循环又调了一次 accept：监听器不能被复活，也不许再有连接被接走。
func aiListenerStopTests() {
    #if os(Windows)
    let endpoint = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Stop-\(UUID().uuidString)")
    #else
    guard let root = aiShortTempDirectory("ipc-stop") else {
        check(false, "a short-lived directory for the stop test is created")
        return
    }
    defer { try? FileManager.default.removeItem(at: root) }
    let endpoint = AILocalEndpoint(address: root.path + "/ai-cli.sock")
    #endif
    guard let listener = try? AILocalListener(endpoint: endpoint) else {
        check(false, "a listener binds a fresh endpoint")
        return
    }
    check(listener.isListening, "the listener starts out listening")
    listener.stop()
    check(!listener.isListening, "stop() stops the listener")

    // 它必须立刻返回、什么都不给。有界地等：万一它卡在那里（修复前的 Windows 实现就是这样，
    // 复活的实例没人连就一直在等），接一条连接把它叫醒并记一笔，不让整套测试挂死
    // 结果放进带锁的盒子里，不在接收线程里改外面捕获的变量
    let late = AITestCell<AILocalListener.Accepted>()
    let lateFailure = AITestCell<AILocalListener.Failure>()
    let returned = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        do {
            late.store(try listener.accept(timeoutMs: 80))
        } catch let failure as AILocalListener.Failure {
            lateFailure.store(failure)
        } catch {
            lateFailure.store(.system("unexpected"))
        }
        returned.signal()
    }
    var outcome = returned.wait(timeout: .now() + 3)
    let hadToUnblock = outcome == .timedOut
    if hadToUnblock {
        if let unblocker = try? AILocalDialer.connect(to: endpoint, timeoutMs: 500) { unblocker.close() }
        outcome = returned.wait(timeout: .now() + 3)
    }
    check(!hadToUnblock && outcome == .success,
          "a late accept() after stop() returns promptly (had to be unblocked: \(hadToUnblock))")
    if case .stream = late.load() {
        check(false, "a late accept() after stop() hands out no stream")
    } else {
        check(lateFailure.load() == nil,
              "a late accept() after stop() returns nothing and does not fail (\(String(describing: lateFailure.load())))")
    }
    check(!listener.isListening, "a late accept() does not resurrect the listener")
    check(aiDialFailure(endpoint) == .hostNotRunning, "after stop() nothing answers on the endpoint")
}

#if os(Windows)
// MARK: Windows：安全描述符、命名管道实例与令牌文件的 ACL（Win32 真核验）

func aiWindowsDaclTests() {
    guard let sid = SocketCompat.LocalPipe.currentUserSID() else {
        check(false, "the current user's SID is readable")
        return
    }
    guard let bytes = SocketCompat.LocalPipeSecurity.descriptor(allowingOnly: sid) else {
        check(false, "a descriptor is built for the current user's SID")
        return
    }

    // 1. 手工拼出来的描述符交给 Win32 自己的解析器
    let audit = SocketCompat.LocalPipe.audit(descriptor: bytes)
    check(audit.failedCall == nil && audit.valid, "IsValidSecurityDescriptor accepts the generated descriptor (\(audit))")
    check(audit.present && !audit.isNull, "GetSecurityDescriptorDacl: a DACL is present and it is not NULL (\(audit))")
    check(audit.aces.count == 1 && audit.aces[0].type == 0x00 && audit.aces[0].mask == 0x1000_0000
          && audit.aces[0].sid == sid,
          "GetAclInformation / GetAce: exactly one ACCESS_ALLOWED_ACE with GENERIC_ALL for the current user (\(audit))")
    check(audit.grants(only: sid), "Win32 agrees that only the current user is granted access")
    check(!audit.grants(only: [1, 1, 0, 0, 0, 0, 0, 0]), "any other SID is not granted access")
    check(!audit.isProtected, "the pipe descriptor does not ask for protection from inheritance")

    // 2. 反例：Dacl 偏移是 0 而 SE_DACL_PRESENT 仍在。这正是修复前发出去的字节——Win32 把它读成 NULL DACL，
    //    也就是所有人完全访问。核验必须认得出来，否则它什么也证明不了
    var nullDacl = bytes
    for index in 16..<20 { nullDacl[index] = 0 }
    let broken = SocketCompat.LocalPipe.audit(descriptor: nullDacl)
    check(broken.valid && broken.present && broken.isNull,
          "a descriptor whose Dacl offset is zero is syntactically valid and reads as a NULL DACL (\(broken))")
    check(!broken.grants(only: sid), "the audit refuses a NULL DACL")
    // 修复前的 40 字节头写法（偏移按 64 位绝对布局写在 32）：Win32 眼里同样是 NULL DACL。
    // 长度跟着当前 SID 走，不能写死：写死过一次，SID 比预想长的机器上测试自己越界崩掉，后面什么都验不成
    let aceSize = 8 + sid.count
    let aclSize = 8 + aceSize
    var legacy = [UInt8](repeating: 0, count: 40 + aclSize)
    legacy[0] = 1
    legacy[2] = 0x04
    legacy[3] = 0x80
    legacy[32] = 40
    legacy[40] = 2
    legacy[42] = UInt8(aclSize & 0xFF)
    legacy[43] = UInt8(aclSize >> 8)
    legacy[44] = 1
    legacy[50] = UInt8(aceSize & 0xFF)
    legacy[51] = UInt8(aceSize >> 8)
    legacy[55] = 0x10
    for (index, byte) in sid.enumerated() { legacy[56 + index] = byte }
    check(legacy.count == 56 + sid.count, "the pre-fix form is rebuilt to the length the pre-fix writer produced (\(legacy.count) bytes)")
    let preFix = SocketCompat.LocalPipe.audit(descriptor: legacy)
    check(preFix.valid && preFix.present && preFix.isNull && !preFix.grants(only: sid),
          "the pre-fix 40-byte header form is a NULL DACL in Win32's eyes (\(preFix))")

    // 3. 实际建出来的管道实例：CreateNamedPipeW 真的用上了这份描述符
    let name = "\\\\.\\pipe\\MatchSticks-AI-Audit-\(UUID().uuidString)"
    let (handle, error) = SocketCompat.LocalPipe.createInstance(name: name, firstInstance: true)
    check(error == 0 && handle != nil, "a pipe instance is created (error \(error))")
    if let handle {
        let live = SocketCompat.LocalPipe.auditDacl(of: handle, pipe: true)
        check(live.failedCall == nil, "GetSecurityInfo reads the live instance's descriptor (\(live))")
        check(live.present && !live.isNull && live.aces.count == 1 && live.aces.first?.sid == sid,
              "the live pipe instance carries exactly one ACE, for the current user (\(live))")
        check(live.grants(only: sid), "the live pipe instance admits the current user only")
        SocketCompat.LocalPipe.release(handle)
    }
}

/// 接走一条连接的那一瞬间 stop() 插进来（#157）。这一拍的管道句柄要么归接走的连接、要么归 stop()，不能两边都当自己的；
/// 之后也不该再建出新实例。窗口只有几百纳秒：多跑几轮，每轮把 stop() 的落点在接受线程醒来前后来回扫。
/// 修复之后每一轮都必须满足不变量；修复之前撞进窗口的轮次会让接走的连接写不进去，或者让端点上重新有人监听。
func aiListenerStopRaceTests() {
    let rounds = 1200
    var refused = 0, unusable = 0, resurrected = 0, woken = 0
    var hung = false
    var sink: UInt64 = 0
    for round in 0..<rounds {
        let endpoint = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Race-\(UUID().uuidString)")
        guard let listener = try? AILocalListener(endpoint: endpoint) else {
            refused += 1
            continue
        }
        let taken = AITestBox()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            if case .stream(let stream) = (try? listener.accept(timeoutMs: 2000)) ?? .none {
                let usable = stream.write(Data([0x5A]), timeoutMs: 500)
                stream.close()
                taken.store(["usable": .bool(usable)])
            }
            done.signal()
        }
        guard let client = try? AILocalDialer.connect(to: endpoint, timeoutMs: 2000) else {
            listener.stop()
            done.wait()
            refused += 1
            continue
        }
        // 忙等一段（0 到十几微秒，随轮次变），把 stop() 的落点错开
        for _ in 0..<(round % 200) {
            for tick in 0..<40 { sink &+= UInt64(tick) &* 0x9E37_79B9_7F4A_7C15 }
        }
        listener.stop()
        // accept() 在 stop() 之后应当立刻返回。没返回就去接一条连接：接得上，说明端点后面还有东西在听
        // （修复之后不会发生），这一下顺便把它叫醒；接不上就再等一会儿。不管哪种都不让整套测试挂死
        var waited = done.wait(timeout: .now() + 0.05)
        if waited == .timedOut {
            if let unblocker = try? AILocalDialer.connect(to: endpoint, timeoutMs: 100) {
                unblocker.close()
                woken += 1
            }
            waited = done.wait(timeout: .now() + 3)
            if waited == .timedOut {
                hung = true
                break
            }
        }
        client.close()
        if let result = taken.load(), result["usable"].boolValue != true { unusable += 1 }
        if listener.isListening { resurrected += 1 }
        // 停了之后不该再有东西在听：还能连上，就是有实例被复活了。超时给 0，打不开就立刻返回，不重试
        let (stray, _) = SocketCompat.LocalPipe.openClient(name: endpoint.address, timeoutMs: 0)
        if let stray {
            resurrected += 1
            SocketCompat.LocalPipe.release(stray)
        }
    }
    if sink == UInt64.max { return }
    check(refused == 0, "every round builds a listener and takes a client (\(refused) of \(rounds) did not)")
    check(unusable == 0,
          "every connection handed out by accept() stays usable when stop() lands at the same moment (\(unusable) of \(rounds))")
    check(resurrected == 0, "nothing listens on the endpoint once stop() has run (\(resurrected) of \(rounds))")
    check(!hung, "accept() always returns after stop()")
    check(woken == 0, "nothing is still listening while a stopped listener has not returned yet (\(woken) of \(rounds))")
}
#endif

// MARK: 令牌文件

private func aiTokenFailure(_ path: String) -> AITokenFile.Failure? {
    do {
        _ = try AITokenFile.read(atPath: path, expectedBytes: 32)
        return nil
    } catch {
        return (error as? AITokenFile.Failure) ?? .untrusted("unexpected")
    }
}

private func aiTokenWriteFailure(_ path: String) -> AITokenFile.Failure? {
    do {
        try AITokenFile.write(Array(repeating: 9, count: 32), toPath: path)
        return nil
    } catch {
        return (error as? AITokenFile.Failure) ?? .untrusted("unexpected")
    }
}

/// 令牌文件：宿主写、客户端读，两边都只认「当前用户的 0600 普通文件」。
func aiTokenFileTests() {
    let root = aiTempDirectory("token")
    defer { try? FileManager.default.removeItem(at: root) }
    let privateDirectory = root.appendingPathComponent("private", isDirectory: true)
    aiMakeDirectory(privateDirectory)
    let path = privateDirectory.path + "/ai-cli.token"
    let token = Array(UInt8(0)...UInt8(31))
    func write(_ bytes: [UInt8]) -> AITokenFile.Failure? {
        do {
            try AITokenFile.write(bytes, toPath: path)
            return nil
        } catch {
            return (error as? AITokenFile.Failure) ?? .untrusted("unexpected")
        }
    }
    check(write(token) == nil, "a token is written")
    check((try? AITokenFile.read(atPath: path, expectedBytes: 32)) == token, "a written token reads back")
    check(aiTokenFailure(path) == nil, "a written token is trusted")
    check(aiTokenWriteFailure(path) == nil, "a token can be rewritten in place")
    check((try? AITokenFile.read(atPath: path, expectedBytes: 32)) == Array(repeating: 9, count: 32), "the rewrite took effect")
    check(aiTokenFailure(path + ".missing") == .untrusted("missing"), "a missing token file is reported as missing")
    #if os(Windows)
    // 令牌文件上真的是「只许当前用户」：建的时候显式写上去、不继承目录；读的时候逐文件核对（#157）
    if let sid = SocketCompat.LocalPipe.currentUserSID(), let audit = SocketCompat.LocalPipe.auditDacl(ofFileAt: path) {
        check(audit.failedCall == nil && audit.present && !audit.isNull && audit.aces.count == 1
              && audit.aces.first?.sid == sid,
              "the token file's DACL is exactly one ACE for the current user (\(audit))")
        check(audit.isProtected, "the token file's DACL does not inherit from its directory")
        check(audit.grants(only: sid), "Win32 agrees that only the current user can reach the token file")
    } else {
        check(false, "the token file's DACL is readable")
    }
    // 靠目录继承权限的文件不被当成令牌，哪怕长度是对的
    let inherited = privateDirectory.path + "/inherited.token"
    check(FileManager.default.createFile(atPath: inherited, contents: Data(repeating: 9, count: 32)),
          "an ordinary file can be planted for the test")
    check(aiTokenFailure(inherited) == .untrusted("acl_not_private"), "a token-length file with an inherited ACL is refused")
    #endif
    #if !os(Windows)
    check(aiPosixPermissions(URL(fileURLWithPath: path)) == 0o600, "the token file is 0600")
    check(aiPosixPermissions(privateDirectory) == 0o700, "the token directory is 0700")

    // 放宽权限之后不再被信任
    try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
    check(aiTokenFailure(path) == .untrusted("readable_by_others"), "a world-readable token file is refused")
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    check(aiTokenFailure(path) == nil, "restoring 0600 makes the token trusted again")

    // 符号链接：不往链接后面写，也不从链接后面读
    let outside = root.appendingPathComponent("outside.token")
    try? Data(repeating: 0x42, count: 32).write(to: outside)
    let linked = privateDirectory.path + "/linked.token"
    try? FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: outside.path)
    check(aiTokenWriteFailure(linked) == .existingFileUntrusted("symbolic_link"), "writing through a symbolic link is refused")
    check((try? Data(contentsOf: outside)) == Data(repeating: 0x42, count: 32), "the link target is untouched")
    check(aiTokenFailure(linked) == .untrusted("symbolic_link"), "reading through a symbolic link is refused")

    // 长度不对（权限保持 0600，这样失败的原因只会是长度）
    let shortPath = privateDirectory.path + "/short.token"
    check(FileManager.default.createFile(atPath: shortPath, contents: Data(repeating: 7, count: 16),
                                         attributes: [.posixPermissions: 0o600]), "a short token file can be planted for the test")
    check(aiTokenFailure(shortPath) == .untrusted("bad_length"), "a token of the wrong length is refused")
    // 位置被目录占着
    check(aiTokenFailure(privateDirectory.path) == .untrusted("not_a_regular_file"), "a directory is not a token file")

    // 目录不可信：不写
    let wideDirectory = root.appendingPathComponent("wide", isDirectory: true)
    aiMakeDirectory(wideDirectory, permissions: 0o755)
    if case .directoryUntrusted(let reason)? = aiTokenWriteFailure(wideDirectory.path + "/ai-cli.token") {
        check(reason.hasPrefix("permissions_"), "a token is not written into a world-accessible directory (\(reason))")
    } else {
        check(false, "a token is not written into a 0755 directory")
    }
    check(!FileManager.default.fileExists(atPath: wideDirectory.path + "/ai-cli.token"), "no token file appears in the refused directory")

    // 不存在的目录：建出来就是 0700
    let freshPath = root.path + "/fresh/ai-cli.token"
    check(aiTokenWriteFailure(freshPath) == nil, "a token can be written into a new directory")
    check(aiPosixPermissions(root.appendingPathComponent("fresh")) == 0o700, "a missing token directory is created 0700")
    #endif
}
