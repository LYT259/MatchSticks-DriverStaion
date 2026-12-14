// DSCoreRoomBench — 支撑代码：时钟、JSON、逐行落盘、端口探测。
//
// 本目标只给联机练习房间第 5 步 5A（docs/bench-checklist.md 2P-1）的本机多实例联测用：
// 不进 scripts/test-*.sh 的全量清单，不随应用打包（scripts/build-app.sh 只拷主程序与模拟器），
// 也不向前端或 C ABI 暴露任何入口。入口见 scripts/room-bench.sh。
import Foundation
import DSCore

/// 系统单调时钟（纳秒）。同一台机器上所有进程读到的是同一个计数器，睡眠期间不走。
/// 与 CoreBridge.monotonicNow、DSClient.monotonicNow 同源；本驱动产生的全部时间戳都是它。
func benchNowNS() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func benchSeconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1_000_000_000 }

func benchJSON(_ object: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return "{}" }
    return text
}

func benchParse(_ text: String) -> [String: Any]? {
    guard let data = text.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
    return object as? [String: Any]
}

/// 按 "a.b.c" 取嵌套字段。
func benchPath(_ object: Any?, _ key: String) -> Any? {
    var current: Any? = object
    for part in key.split(separator: ".") {
        guard let dictionary = current as? [String: Any], let next = dictionary[String(part)] else { return nil }
        current = next
    }
    return current
}

func benchFlag(_ object: Any?, _ key: String) -> Bool { (benchPath(object, key) as? Bool) ?? false }
func benchNumber(_ object: Any?, _ key: String) -> Int? { (benchPath(object, key) as? NSNumber)?.intValue }
func benchDouble(_ object: Any?, _ key: String) -> Double? { (benchPath(object, key) as? NSNumber)?.doubleValue }
func benchText(_ object: Any?, _ key: String) -> String? { benchPath(object, key) as? String }

func benchHex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

/// 等到条件成立；超时返回 false。轮询间隔 10ms。
func benchWait(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = benchNowNS() &+ UInt64(timeout * 1_000_000_000)
    while true {
        if condition() { return true }
        if benchNowNS() >= deadline { return false }
        Thread.sleep(forTimeInterval: 0.01)
    }
}

/// 逐行追加的 JSONL 文件。每写一行落一次盘：进程被结束时已经写下的行都还在。
final class JSONLWriter: @unchecked Sendable {
    let path: String
    private let handle: FileHandle
    private let lock = NSLock()

    init?(path: String) {
        guard FileManager.default.createFile(atPath: path, contents: nil),
              let handle = FileHandle(forWritingAtPath: path) else { return nil }
        self.path = path
        self.handle = handle
        _ = try? handle.seekToEnd()
    }

    deinit { try? handle.close() }

    func write(line: String) {
        lock.lock(); defer { lock.unlock() }
        handle.write(Data((line + "\n").utf8))
    }

    func write(_ object: [String: Any]) { write(line: benchJSON(object)) }

    func write(text: String) {
        lock.lock(); defer { lock.unlock() }
        handle.write(Data((text + "\n").utf8))
    }
}

/// 纯文本日志（模拟器标准输出之类）。
final class TextWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()

    init?(path: String) {
        guard FileManager.default.createFile(atPath: path, contents: nil),
              let handle = FileHandle(forWritingAtPath: path) else { return nil }
        self.handle = handle
        _ = try? handle.seekToEnd()
    }

    deinit { try? handle.close() }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        handle.write(data)
    }
}

// MARK: 端口探测

/// 一个端口此刻在本机是否空闲：TCP 与 UDP 各自在 0.0.0.0 与 127.0.0.1 上试绑一次，随即释放。
/// 探测不设地址复用：任何套接字（包括设了 SO_REUSEADDR 的）占着这个端口都会让绑定失败。
/// `tolerateTimeWait` 给收尾复核用：监听刚关掉的端口上会留几十秒 TIME_WAIT 连接，它们没有主，不是占用者。
/// 这时 TCP 这一路带着 SO_REUSEADDR 再试一次——还绑不上才是真有进程在听；UDP 没有 TIME_WAIT，照旧从严。
func benchPortIsFree(_ port: UInt16, tolerateTimeWait: Bool = false) -> Bool {
    func tryBind(_ open: () -> Int32, _ address: SocketCompat.Address, reuse: Bool = false) -> Bool {
        var target = address
        let fd = open()
        guard fd >= 0 else { return false }
        if reuse { _ = SocketCompat.setReuseAddress(fd) }
        let bound = SocketCompat.bindSocket(fd, &target)
        SocketCompat.closeSocket(fd)
        return bound == 0
    }
    for address in [SocketCompat.anyAddress(port: port), SocketCompat.loopbackAddress(port: port)] {
        guard tryBind(SocketCompat.udpSocket, address) else { return false }
        guard tryBind(SocketCompat.tcpSocket, address)
            || (tolerateTimeWait && tryBind(SocketCompat.tcpSocket, address, reuse: true)) else { return false }
    }
    return true
}

/// 从 `first` 起找一个 TCP 与 UDP 同号都空闲的端口；找不到返回 nil。
func benchPickPort(first: UInt16, attempts: Int = 512) -> UInt16? {
    var candidate = UInt32(first)
    for _ in 0..<max(1, attempts) {
        if candidate > UInt32(UInt16.max) { return nil }
        let port = UInt16(candidate)
        if benchPortIsFree(port), benchPortIsFree(port) { return port }
        candidate += 1
    }
    return nil
}

// MARK: 子进程

enum BenchProcessError: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self {
        case .failed(let message): return message
        }
    }
}

/// 拉起一个子进程。标准输出与标准错误各写进一个文件（给定路径时）。
func benchSpawn(executable: String, arguments: [String], environment: [String: String],
                stdoutPath: String?, stderrPath: String?) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if !environment.isEmpty {
        var merged = ProcessInfo.processInfo.environment
        for (key, value) in environment { merged[key] = value }
        process.environment = merged
    }
    if let stdoutPath {
        guard FileManager.default.createFile(atPath: stdoutPath, contents: nil),
              let handle = FileHandle(forWritingAtPath: stdoutPath) else {
            throw BenchProcessError.failed("无法创建输出文件 \(stdoutPath)")
        }
        _ = try? handle.seekToEnd()
        process.standardOutput = handle
    }
    if let stderrPath {
        guard FileManager.default.createFile(atPath: stderrPath, contents: nil),
              let handle = FileHandle(forWritingAtPath: stderrPath) else {
            throw BenchProcessError.failed("无法创建输出文件 \(stderrPath)")
        }
        _ = try? handle.seekToEnd()
        process.standardError = handle
    }
    try process.run()
    return process
}

/// 结束自己拉起的子进程：先 terminate，三秒内没退再 SIGKILL。只对本驱动创建的进程调用。
func benchTerminate(_ process: Process?) {
    guard let process, process.isRunning else { return }
    process.terminate()
    let deadline = benchNowNS() &+ 3_000_000_000
    while process.isRunning, benchNowNS() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    let final = benchNowNS() &+ 3_000_000_000
    while process.isRunning, benchNowNS() < final { Thread.sleep(forTimeInterval: 0.02) }
}
