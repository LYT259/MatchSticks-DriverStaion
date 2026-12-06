import Foundation
import DSCore

// MARK: 本地服务边界：内置 WebUI（6768）与 NT4（6767）
//
// 全部走真实回环套接字，从「线缆上」验证行为：Host / Origin / Sec-Fetch-Site / Content-Type
// 校验防 DNS Rebinding 与跨站简单请求，日志下载不得经符号链接逃出日志目录；NT4 的帧长上限与
// 读取超时在 PR #131（nt4LifecycleHardeningTests），这里补「合法的 64-bit 大帧照常处理」。

private struct BoundaryHTTPResponse {
    var status: Int
    var body: Data
}

private func boundaryHTTPRequest(port: UInt16, _ raw: String) -> BoundaryHTTPResponse? {
    guard let fd = socketConnect(host: "127.0.0.1", port: port) else { return nil }
    defer { SocketCompat.closeSocket(fd) }
    SocketCompat.setReceiveTimeout(fd, seconds: 5)
    guard WebUIServer.send(fd, Data(raw.utf8)) else { return nil }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while data.count <= 2_000_000 {
        let n = SocketCompat.receive(fd, &buffer, buffer.count)
        if n <= 0 { break }
        data.append(contentsOf: buffer[0..<n])
    }
    // 头与体按字节切分：日志体可以是任意二进制，不能先整体转成字符串
    let separator = Data("\r\n\r\n".utf8)
    guard let range = data.range(of: separator) else { return nil }
    let head = String(decoding: data[data.startIndex..<range.lowerBound], as: UTF8.self)
    let status = Int(head.split(separator: " ").dropFirst().first ?? "") ?? 0
    return BoundaryHTTPResponse(status: status, body: Data(data[range.upperBound...]))
}

func webuiBoundarySocketTests() {
    let (env, dir) = makeWebUITempEnv()
    defer { try? FileManager.default.removeItem(at: dir) }
    let fm = FileManager.default
    let secret = Data("OUTSIDE-SECRET-0x5ECRET".utf8)
    let outside = fm.temporaryDirectory
        .appendingPathComponent("matchsticks-webui-outside-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: outside) }
    fm.createFile(atPath: outside.appendingPathComponent("outside.dslog").path, contents: secret)
    fm.createFile(atPath: dir.appendingPathComponent("real.dslog").path, contents: Data([0xAB, 0xCD]))
    // 日志目录里的两个符号链接：一个指向目录外的文件，一个指向目录内的真实日志
    let linkInside = (try? fm.createSymbolicLink(
        atPath: dir.appendingPathComponent("inside.dslog").path,
        withDestinationPath: dir.appendingPathComponent("real.dslog").path)) != nil
    let linkOutside = (try? fm.createSymbolicLink(
        atPath: dir.appendingPathComponent("escape.dslog").path,
        withDestinationPath: outside.appendingPathComponent("outside.dslog").path)) != nil

    let server = WebUIServer(port: 0, environment: env) // 内核分配端口，不与真实实例冲突
    server.start()
    var port: UInt16 = 0
    for _ in 0..<100 where port == 0 {
        Thread.sleep(forTimeInterval: 0.05)
        port = server.boundPort
    }
    guard port > 0 else {
        check(false, "WebUI 边界：服务绑定了临时端口")
        server.stop()
        return
    }
    let host = "127.0.0.1:\(port)"

    // ===== Host：只认本机地址，DNS Rebinding 的域名一律 403 =====
    let local = boundaryHTTPRequest(port: port, "GET /api/status HTTP/1.1\r\nHost: \(host)\r\n\r\n")
    check(local?.status == 200, "WebUI：Host 为本机地址的请求照常服务（got \(local?.status ?? 0)）")
    let localhost = boundaryHTTPRequest(port: port, "GET /api/status HTTP/1.1\r\nHost: localhost:\(port)\r\n\r\n")
    check(localhost?.status == 200, "WebUI：Host 为 localhost 的请求照常服务（got \(localhost?.status ?? 0)）")
    for evilHost in ["evil.example:\(port)", "127.0.0.1.evil.example", "localhost.evil.example", "evil.example"] {
        let response = boundaryHTTPRequest(port: port, "GET /api/status HTTP/1.1\r\nHost: \(evilHost)\r\n\r\n")
        check(response?.status == 403,
              "WebUI：Host=\(evilHost) 的请求被拒绝（got \(response?.status ?? 0)）")
    }
    let noHost = boundaryHTTPRequest(port: port, "GET /api/status HTTP/1.1\r\n\r\n")
    check(noHost?.status == 403, "WebUI：缺少 Host 的请求被拒绝（got \(noHost?.status ?? 0)）")

    // ===== 跨站 POST / CSRF =====
    let body = "{\"teamNumber\":\"4321\"}"
    let plain = boundaryHTTPRequest(port: port,
        "POST /api/settings HTTP/1.1\r\nHost: \(host)\r\nContent-Type: text/plain\r\n"
        + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
    check(plain?.status == 415, "WebUI：text/plain 的设置写入被拒绝（got \(plain?.status ?? 0)）")
    let form = boundaryHTTPRequest(port: port,
        "POST /api/settings HTTP/1.1\r\nHost: \(host)\r\nContent-Type: application/x-www-form-urlencoded\r\n"
        + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
    check(form?.status == 415, "WebUI：表单编码的设置写入被拒绝（got \(form?.status ?? 0)）")
    let crossOrigin = boundaryHTTPRequest(port: port,
        "POST /api/settings HTTP/1.1\r\nHost: \(host)\r\nOrigin: https://evil.example\r\n"
        + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
    check(crossOrigin?.status == 403, "WebUI：跨站 Origin 的 JSON 写入被拒绝（got \(crossOrigin?.status ?? 0)）")
    let nullOrigin = boundaryHTTPRequest(port: port,
        "POST /api/settings HTTP/1.1\r\nHost: \(host)\r\nOrigin: null\r\n"
        + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
    check(nullOrigin?.status == 403, "WebUI：Origin: null 的写入被拒绝（got \(nullOrigin?.status ?? 0)）")
    let crossSite = boundaryHTTPRequest(port: port,
        "POST /api/settings HTTP/1.1\r\nHost: \(host)\r\nSec-Fetch-Site: cross-site\r\n"
        + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
    check(crossSite?.status == 403, "WebUI：Sec-Fetch-Site: cross-site 的写入被拒绝（got \(crossSite?.status ?? 0)）")
    check(env.listSettings()["teamNumber"] == "2590",
          "WebUI：被拒绝的写入都没有改动设置（teamNumber=\(env.listSettings()["teamNumber"] ?? "nil")）")
    let crossSiteRead = boundaryHTTPRequest(port: port,
        "GET /api/settings HTTP/1.1\r\nHost: \(host)\r\nSec-Fetch-Site: cross-site\r\n\r\n")
    check(crossSiteRead?.status == 403, "WebUI：跨站读取同样被拒绝（got \(crossSiteRead?.status ?? 0)）")

    // ===== 同源 JSON 写入照常 =====
    let sameOrigin = boundaryHTTPRequest(port: port,
        "POST /api/settings HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\nSec-Fetch-Site: same-origin\r\n"
        + "Content-Type: application/json; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
    check(sameOrigin?.status == 200 && env.listSettings()["teamNumber"] == "4321",
          "WebUI：同源 JSON 写入照常生效（got \(sameOrigin?.status ?? 0)）")
    let typed = boundaryHTTPRequest(port: port,
        "POST /api/settings HTTP/1.1\r\nHost: \(host)\r\ncontent-type: APPLICATION/JSON\r\n"
        + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
    check(typed?.status == 200, "WebUI：Content-Type 大小写与参数不影响判定（got \(typed?.status ?? 0)）")

    // ===== 日志下载的符号链接边界 =====
    guard linkInside, linkOutside else {
        check(false, "WebUI：夹具需要能在临时目录创建符号链接（inside=\(linkInside) outside=\(linkOutside)）")
        server.stop()
        return
    }
    let real = boundaryHTTPRequest(port: port, "GET /logs/real.dslog HTTP/1.1\r\nHost: \(host)\r\n\r\n")
    check(real?.status == 200 && real?.body == Data([0xAB, 0xCD]), "WebUI：目录内的真实日志照常下载")
    let inside = boundaryHTTPRequest(port: port, "GET /logs/inside.dslog HTTP/1.1\r\nHost: \(host)\r\n\r\n")
    check(inside?.status == 200 && inside?.body == Data([0xAB, 0xCD]),
          "WebUI：指向目录内真实日志的符号链接照常下载（got \(inside?.status ?? 0)）")
    let escape = boundaryHTTPRequest(port: port, "GET /logs/escape.dslog HTTP/1.1\r\nHost: \(host)\r\n\r\n")
    check(escape?.status == 404 && escape?.body != secret,
          "WebUI：指向日志目录外的符号链接不能下载（got \(escape?.status ?? 0)）")

    server.stop()
}

// MARK: NT4：合法的 64-bit 长度大帧照常处理
//
// NT4 的帧长上限、握手 / 读超时与关闭生命周期由 PR #131 落地（nt4LifecycleHardeningTests）。
// 这里补它的另一面：上限不能误伤合法帧——载荷超过 65535 字节时 RFC 6455 要求用 8 字节长度，
// WPILib 客户端发大段 announce / OpMode 时就是这么发的。

private func nt4BoundaryEndpoint(_ server: NT4Server) -> (host: String, port: UInt16)? {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let endpoint = server.listeningEndpoint { return endpoint }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return nil
}

private func nt4BoundaryConnect(port: UInt16) -> Int32? {
    let sock = SocketCompat.tcpSocket()
    guard sock >= 0, var address = SocketCompat.address("127.0.0.1", port: port) else { return nil }
    guard SocketCompat.connectSocket(sock, &address) == 0 else {
        SocketCompat.closeSocket(sock)
        return nil
    }
    SocketCompat.setReceiveTimeout(sock, seconds: 3)
    return sock
}

private func nt4BoundaryHandshake(port: UInt16) -> Int32? {
    guard let sock = nt4BoundaryConnect(port: port) else { return nil }
    let request = "GET /nt HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    guard SocketCompat.sendData(sock, Data(request.utf8)) == request.utf8.count else {
        SocketCompat.closeSocket(sock)
        return nil
    }
    var header = Data()
    var byte: UInt8 = 0
    while header.count < 4096 {
        guard SocketCompat.receive(sock, &byte, 1) == 1 else { break }
        header.append(byte)
        if header.suffix(4) == Data([0x0D, 0x0A, 0x0D, 0x0A]) { break }
    }
    guard String(decoding: header, as: UTF8.self).contains("101") else {
        SocketCompat.closeSocket(sock)
        return nil
    }
    return sock
}

/// 直接按 RFC 6455 的 64-bit 长度形态写一帧（带掩码）。
private func nt4SendRawFrame(_ sock: Int32, opcode: UInt8, declaredLength: UInt64, payload: [UInt8]) {
    var frame: [UInt8] = [0x80 | opcode, 0x80 | 127]
    for shift in stride(from: 56, through: 0, by: -8) {
        frame.append(UInt8((declaredLength >> UInt64(shift)) & 0xFF))
    }
    let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
    frame.append(contentsOf: mask)
    frame.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
    _ = SocketCompat.sendAll(sock, Data(frame))
}

/// 合法的 64-bit 长度帧：70000 字节的 JSON 数组，首尾各夹一条 publish。
private func nt4BigTextFrame() -> [UInt8] {
    let padding = String(repeating: "x", count: 70_000)
    let text = "[{\"method\":\"publish\",\"params\":{\"name\":\"/Boundary/Big\",\"pubuid\":1,\"type\":\"boolean\",\"properties\":{}}},"
        + "{\"method\":\"pad\",\"params\":{\"x\":\"\(padding)\"}},"
        + "{\"method\":\"publish\",\"params\":{\"name\":\"/Boundary/Last\",\"pubuid\":2,\"type\":\"boolean\",\"properties\":{}}}]"
    return Array(text.utf8)
}

func nt4LargeFrameAcceptedTests() {
    let server = NT4Server(port: 0)
    server.start(loopbackOnly: true)
    guard let endpoint = nt4BoundaryEndpoint(server) else {
        check(false, "NT4 大帧：回环监听真实启动")
        server.stop()
        return
    }
    if let sock = nt4BoundaryHandshake(port: endpoint.port) {
        let text = nt4BigTextFrame()
        check(text.count > 65_535, "NT4 大帧夹具：载荷确实超过 16-bit 长度上限（\(text.count) 字节）")
        nt4SendRawFrame(sock, opcode: 0x1, declaredLength: UInt64(text.count), payload: text)
        var sawBig = false
        var sawLast = false
        for _ in 0..<4 {
            guard let frame = NT4Server.readTestFrame(sock), frame.opcode == 0x1 else { continue }
            // JSONSerialization 会把名字里的 / 写成 \/，按不含斜杠的片段匹配
            let payload = String(decoding: frame.payload, as: UTF8.self)
            if payload.contains("Big") { sawBig = true }
            if payload.contains("Last") { sawLast = true }
        }
        check(sawBig && sawLast, "NT4：超过 65535 字节的合法 64-bit 长度帧照常处理，首尾两条 publish 都有应答")
        SocketCompat.closeSocket(sock)
    } else { check(false, "NT4 大帧：夹具握手失败") }
    // 大帧之后新的握手照常成功
    if let sock = nt4BoundaryHandshake(port: endpoint.port) {
        check(true, "NT4：大帧之后新的握手照常成功")
        SocketCompat.closeSocket(sock)
    } else { check(false, "NT4：大帧之后新的握手照常成功") }
    server.stop()
}

// MARK: WebUI 准入的纯函数判定

func webuiAdmissionTests() {
    let (env, dir) = makeWebUITempEnv()
    defer { try? FileManager.default.removeItem(at: dir) }

    check(["127.0.0.1", "127.0.0.1:6768", "localhost", "localhost:6768", "LOCALHOST:6768", "127.0.0.1:1"]
            .allSatisfy(WebUIServer.isLoopbackHostHeader), "WebUI Host：本机地址（可带端口、不分大小写）放行")
    let notLocal = ["", "127.0.0.1.", "127.0.0.1:", "127.0.0.1:65536x", "127.0.0.1:0x10", "127.0.0.1:1:2",
                    "127.0.0.1:123456", "localhost:6768:", "127.0.0.2", "0.0.0.0", "[::1]:6768",
                    "localhost.evil.example", "127.0.0.1.evil.example", "evil.example", "127.0.0.1@evil.example"]
    for bad in notLocal {
        check(!WebUIServer.isLoopbackHostHeader(bad), "WebUI Host：\(bad.debugDescription) 不算本机地址")
    }

    check(WebUIServer.isJSONContentType("application/json")
            && WebUIServer.isJSONContentType("application/json; charset=utf-8")
            && WebUIServer.isJSONContentType("  Application/JSON ; charset=UTF-8  "), "WebUI Content-Type：JSON 及其参数放行")
    check(!WebUIServer.isJSONContentType(nil) && !WebUIServer.isJSONContentType("") && !WebUIServer.isJSONContentType("text/plain")
            && !WebUIServer.isJSONContentType("application/x-www-form-urlencoded")
            && !WebUIServer.isJSONContentType("application/jsonx") && !WebUIServer.isJSONContentType("text/html; application/json"),
          "WebUI Content-Type：缺失、简单请求类型与伪装后缀都拒绝")

    let host = "127.0.0.1:6768"
    check(WebUIServer.admission(method: "GET", headers: ["host": host]) == nil, "WebUI 准入：本机 Host 的读取放行")
    check(WebUIServer.admission(method: "GET", headers: [:])?.status == 403, "WebUI 准入：缺少 Host → 403")
    check(WebUIServer.admission(method: "GET", headers: ["host": "evil.example"])?.status == 403,
          "WebUI 准入：非本机 Host → 403")
    for site in ["same-origin", "none", "Same-Origin"] {
        check(WebUIServer.admission(method: "GET", headers: ["host": host, "sec-fetch-site": site]) == nil,
              "WebUI 准入：Sec-Fetch-Site=\(site) 放行")
    }
    for site in ["cross-site", "same-site"] {
        check(WebUIServer.admission(method: "GET", headers: ["host": host, "sec-fetch-site": site])?.status == 403,
              "WebUI 准入：Sec-Fetch-Site=\(site) → 403")
    }
    check(WebUIServer.admission(method: "GET", headers: ["host": host, "origin": "http://127.0.0.1:6768"]) == nil,
          "WebUI 准入：同源 Origin 放行")
    for origin in ["https://127.0.0.1:6768", "http://localhost:6768", "http://127.0.0.1", "http://127.0.0.1:9999",
                   "https://evil.example", "null", "http://127.0.0.1:6768.evil.example"] {
        check(WebUIServer.admission(method: "POST", headers: ["host": host, "origin": origin,
                                                               "content-type": "application/json"])?.status == 403,
              "WebUI 准入：Origin=\(origin) → 403")
    }
    let body = Data("{\"teamNumber\":\"4321\"}".utf8)
    let json = "application/json"
    check(WebUIServer.admission(method: "POST", headers: ["host": host])?.status == 415,
          "WebUI 准入：写操作缺少 Content-Type → 415")
    check(WebUIServer.admission(method: "POST", headers: ["host": host, "content-type": "text/plain"])?.status == 415,
          "WebUI 准入：写操作 text/plain → 415")
    check(WebUIServer.admission(method: "POST", headers: ["host": host, "content-type": json]) == nil,
          "WebUI 准入：写操作 JSON 放行")
    check(WebUIServer.admission(method: "GET", headers: ["host": host]) == nil,
          "WebUI 准入：读取不要求 Content-Type")

    // 路由入口本身先过准入：直接调 route 也绕不过去
    let rebinding = WebUIServer.route(method: "POST", target: "/api/settings",
                                      headers: ["host": "evil.example", "content-type": json], body: body, env: env)
    check(rebinding.status == 403 && env.listSettings()["teamNumber"] == "2590",
          "WebUI 路由：DNS Rebinding 域名的写入被拒且设置未变")
    let crossSite = WebUIServer.route(method: "POST", target: "/api/settings",
                                      headers: ["host": host, "origin": "https://evil.example", "content-type": json],
                                      body: body, env: env)
    check(crossSite.status == 403 && env.listSettings()["teamNumber"] == "2590",
          "WebUI 路由：跨站 Origin 的 JSON 写入被拒且设置未变")
    let allowed = WebUIServer.route(method: "POST", target: "/api/settings",
                                    headers: ["host": host, "origin": "http://\(host)",
                                              "sec-fetch-site": "same-origin", "content-type": json],
                                    body: body, env: env)
    check(allowed.status == 200 && env.listSettings()["teamNumber"] == "4321",
          "WebUI 路由：同源 JSON 写入生效")
}

