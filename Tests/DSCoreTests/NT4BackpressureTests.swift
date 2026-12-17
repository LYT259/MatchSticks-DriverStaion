import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import DSCore

// MARK: NT4 写方向背压与连接数上限
//
// 读方向（帧长上限、握手 / 读超时）由 PR #131 落地，描述符归属由 PR #135 落地。这里补写方向：
// 50Hz 控制环调用的 set() 不能被任何一个慢客户端拖住；写往同一条连接的帧严格串行；
// 慢客户端被断开而不是被迁就；服务端的客户端连接数有上限。全部用回环临时端口（port: 0）。

let nt4BackpressureTopic = "/Dscomm/Control/ControlData"
let nt4BackpressureType = "proto:mrc.proto.ProtobufControlData"
let nt4BackpressureSubscribe = Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"/Dscomm/Control/\"],\"subuid\":7,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8)

// MARK: 夹具

final class NT4BackpressureLogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

/// 三类限频日志。tr() 按运行环境挑语言，所以中文键和英文译文都认
private func nt4Logs(_ lines: [String], zh: String, en: String) -> [String] {
    lines.filter { $0.contains("NT4") && ($0.contains(zh) || $0.contains(en)) }
}

private func nt4QueueFullLogs(_ lines: [String]) -> [String] {
    nt4Logs(lines, zh: "队列已满", en: "queue is full")
}

private func nt4WriteFailureLogs(_ lines: [String]) -> [String] {
    nt4Logs(lines, zh: "写超时", en: "timed out")
}

private func nt4RefusalLogs(_ lines: [String]) -> [String] {
    nt4Logs(lines, zh: "连接数已达上限", en: "connection limit")
}

/// 轮询等到条件成立；返回有没有等到
private func nt4Wait(until done: () -> Bool, limit: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while Date() < deadline {
        if done() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return done()
}

#if !os(Windows)
/// 一轮夹具的套接字账本（#277）。
///
/// 全进程的套接字快照里会有别人的套接字：前一个用例还在收尾，或者别的子系统临时开的。拿整张快照
/// 逐个 fd 号比对、再比总个数，别人的套接字一关就成了「少了 1 个」。所以有没有泄漏分两笔记：
/// - 夹具自己的：本地或对端落在本夹具回环端口上的套接字，监听、服务器接入的、测试手里的客户端都算。
///   按端口认，不按 fd 号，编号被复用也藏不住；
/// - 认不出归属的：取基线之后才出现的 fd 号，并且是 IPv4 流式套接字。没绑地址的套接字只能靠这一笔
///   发现。夹具只造得出这一种（服务器和测试都经 SocketCompat.tcpSocket()），别的种类不会是夹具的
///   泄漏，不算：Linux 上 libdispatch 每起一个工作线程、给它设优先级失败时（非特权用户上就是）记一条
///   日志，经 glibc 的 syslog 连 /dev/log，在进程里留下一个 AF_UNIX 数据报套接字；新起的进程里它
///   正好开在夹具运行期间。
///
/// 基线逐轮取。基线里有、这期间关掉的 fd 号是别人的套接字在收尾，记下来只为诊断，不算问题：
/// 关掉的描述符不可能是泄漏，个数变少也就不是泄漏的证据。还会误报的只剩一种：别的子系统在
/// 夹具运行期间新开了一个 IPv4 流式套接字，并且一直开到判定的时候。
///
/// 用例中途要核对「夹具端口上还是原来那些套接字」时用 onFixturePort()：只看夹具端口上的，按地址样子比，不看编号。
struct NT4FixtureSocketLedger {
    struct Verdict {
        /// 还挂在本夹具端口上的套接字
        let fixture: [String]
        /// 基线里没有的 fd 号，又不在夹具端口上，并且是 IPv4 流式套接字
        let unattributed: [String]
        /// 基线里没有、又不是 IPv4 流式套接字的 fd 号：夹具造不出这种，记下来只为诊断
        let foreignNew: [String]
        /// 基线里有、这期间关掉的 fd 号，带着取基线时的样子
        let released: [String]

        var isClean: Bool { fixture.isEmpty && unattributed.isEmpty }

        /// 不干净时写进问题清单的那一句；干净时是 nil
        var problem: String? {
            guard !isClean else { return nil }
            var parts: [String] = []
            if !fixture.isEmpty { parts.append("夹具端口上还挂着 \(fixture.count) 个套接字（\(fixture.joined(separator: "、"))）") }
            if !unattributed.isEmpty { parts.append("多出 \(unattributed.count) 个认不出归属的描述符（\(unattributed.joined(separator: "、"))）") }
            if !foreignNew.isEmpty { parts.append("这期间别人新开了 \(foreignNew.count) 个不是 IPv4 流式的套接字（\(foreignNew.joined(separator: "、"))）") }
            if !released.isEmpty { parts.append("基线里另有 \(released.count) 个别人的套接字在这期间关掉（\(released.joined(separator: "、"))）") }
            return parts.joined(separator: "；")
        }
    }

    private let baseline: Set<Int>
    private var appearance: [Int: String] = [:]
    private var ports: Set<UInt16> = []

    /// 取基线。在夹具起服务器之前调：夹具自己的套接字都算「基线之后才出现的」
    init() {
        let open = nt4OpenSocketDescriptors()
        baseline = open
        for fd in open { appearance[fd] = nt4DescriptorLabel(Int32(fd)) }
    }

    /// 夹具的监听端口起来了之后登记
    mutating func track(port: UInt16) { ports.insert(port) }

    /// 夹具端口上此刻挂着的套接字，按角色分开、按地址样子排好，不带编号。
    /// 别人的套接字不在这个口上，进不来；编号被复用也换不掉地址。拿两个时刻的返回值比相等，就是「夹具端口上一模一样」
    func onFixturePort() -> [NT4FixtureSocket] {
        var found: [NT4FixtureSocket] = []
        for descriptor in nt4OpenSocketDescriptors() {
            let fd = Int32(descriptor)
            guard nt4IsOnFixturePort(fd, ports) else { continue }
            let local = SocketCompat.localAddress(fd).map { SocketCompat.port(of: $0) }
            let peer = SocketCompat.peerAddress(fd).map { SocketCompat.port(of: $0) }
            let role: NT4FixtureSocket.Role
            if let local, ports.contains(local) { role = peer == nil ? .listening : .accepted }
            else { role = .client }
            found.append(NT4FixtureSocket(role: role, address: nt4DescriptorLabel(fd)))
        }
        return found.sorted { $0.address < $1.address }
    }

    /// 等夹具的套接字放干净、也没有新 fd 号留下来；到期还剩什么就如实返回什么
    func settle(limit: TimeInterval) -> Verdict {
        func measure() -> Verdict {
            let open = nt4OpenSocketDescriptors()
            let mine = open.filter { nt4IsOnFixturePort(Int32($0), ports) }
            let fresh = open.subtracting(baseline).subtracting(mine).sorted()
            func label(_ fd: Int) -> String { "fd \(fd)（\(nt4DescriptorLabel(Int32(fd)))）" }
            return Verdict(
                fixture: mine.sorted().map(label),
                unattributed: fresh.filter { nt4IsIPv4StreamSocket(Int32($0)) }.map(label),
                foreignNew: fresh.filter { !nt4IsIPv4StreamSocket(Int32($0)) }.map(label),
                released: baseline.subtracting(open).sorted().map { "fd \($0)（\(appearance[$0] ?? "样子没记到")）" })
        }
        var verdict = measure()
        let deadline = Date().addingTimeInterval(limit)
        while !verdict.isClean && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            verdict = measure()
        }
        return verdict
    }
}

#if os(Linux)
// Glibc 把 SOCK_* 导入成枚举 __socket_type；socket(2) 的类型参数和 getsockopt(SO_TYPE) 读出来的都是 Int32
private let nt4StreamSocketType = Int32(SOCK_STREAM.rawValue)
private let nt4DatagramSocketType = Int32(SOCK_DGRAM.rawValue)
#else
private let nt4StreamSocketType = SOCK_STREAM
private let nt4DatagramSocketType = SOCK_DGRAM
#endif

/// 夹具端口上的一个套接字：什么角色，本地与对端的地址。不带编号
struct NT4FixtureSocket: Equatable, CustomStringConvertible {
    enum Role: String {
        /// 本地是夹具端口，没有对端
        case listening = "监听"
        /// 本地是夹具端口：服务器接入的连接，被拒而当场关掉的那种关了就不再在
        case accepted = "服务器接入的连接"
        /// 对端是夹具端口：测试手里的客户端
        case client = "测试手里的客户端"
    }
    let role: Role
    let address: String

    var description: String { "\(role.rawValue)（\(address)）" }
}

/// IPv4 流式套接字，没绑地址的也算：夹具只造这一种，认不出归属的新 fd 号里只数它
private func nt4IsIPv4StreamSocket(_ fd: Int32) -> Bool {
    var type: Int32 = 0
    var length = socklen_t(MemoryLayout<Int32>.size)
    return getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &length) == 0 && type == nt4StreamSocketType
        && SocketCompat.localAddress(fd) != nil
}

/// 本地或对端是 127.0.0.1 上这些端口之一的套接字
private func nt4IsOnFixturePort(_ fd: Int32, _ ports: Set<UInt16>) -> Bool {
    func matches(_ address: sockaddr_in?) -> Bool {
        guard var address else { return false }
        return SocketCompat.ipString(of: &address) == "127.0.0.1" && ports.contains(SocketCompat.port(of: address))
    }
    return matches(SocketCompat.localAddress(fd)) || matches(SocketCompat.peerAddress(fd))
}

/// 诊断用：一个套接字描述符此刻的本地与对端
private func nt4DescriptorLabel(_ fd: Int32) -> String {
    func text(_ address: sockaddr_in?) -> String {
        guard var address else { return "无" }
        return "\(SocketCompat.ipString(of: &address)):\(SocketCompat.port(of: address))"
    }
    return "本地 \(text(SocketCompat.localAddress(fd)))，对端 \(text(SocketCompat.peerAddress(fd)))"
}
#endif

// MARK: 套接字账本的回归：什么算泄漏、什么不算，每种情形用真服务器和真连接各摆一次

#if !os(Windows)
/// 账本回归用的夹具：先取基线，再起一台回环服务器和一个已握手的客户端，并把监听端口登记进账本
private final class NT4LedgerFixture {
    var ledger = NT4FixtureSocketLedger()
    let server = NT4Server(port: 0)
    let client: Int32
    let port: UInt16

    init?(_ label: String) {
        server.start(loopbackOnly: true)
        let port = nt4ListeningEndpoint(server)?.port ?? 0
        guard let upgraded = nt4TestUpgradedClient(server, label: label) else {
            server.stop()
            return nil
        }
        client = upgraded.sock
        self.port = port
        ledger.track(port: port)
    }

    /// 和写压测同一个收尾顺序：先 stop()，再关测试手里的客户端，等连接表和写线程清空，最后让账本给结论
    func settle(limit: TimeInterval = 3) -> NT4FixtureSocketLedger.Verdict {
        server.stop()
        SocketCompat.closeSocket(client)
        _ = nt4Wait(until: { server.connectionCount == 0 && server.writerThreadCountForTest == 0 }, limit: 3)
        return ledger.settle(limit: limit)
    }
}
#endif

func nt4FixtureSocketLedgerTests() {
    #if !os(Windows)
    // 这里种下、dup 出来、忘了关的描述符都由本测试自己关；按 close() 当时的返回值记，
    // 不按 fd 号事后回查（号早分给下一台服务器了）。夹具端口留着，收尾时按端口回查
    var fixturePorts: Set<UInt16> = []
    var injectionsClosed = true
    func adopt(_ fixture: NT4LedgerFixture) { fixturePorts.insert(fixture.port) }

    // 1. 别人的套接字在基线里，本轮期间正常关掉：不是泄漏（#277）
    do {
        let foreign = SocketCompat.tcpSocket()      // 取基线之前就有：算「别人的」
        guard let fixture = NT4LedgerFixture("NT4 套接字账本夹具（别人的套接字）") else {
            close(foreign)
            return
        }
        adopt(fixture)
        injectionsClosed = close(foreign) == 0 && injectionsClosed   // 像前一个用例的异步关闭
        let verdict = fixture.settle()
        check(verdict.isClean,
              "NT4 套接字账本：基线里别人的套接字在本轮期间关掉，不算泄漏（\(verdict.problem ?? "干净")）")
        check(verdict.released.contains { $0.hasPrefix("fd \(foreign)（") },
              "NT4 套接字账本：关掉的那个记成别人的收尾，带着取基线时的样子（\(verdict.released)）")
    }

    // 2. 服务器接入的套接字真泄漏：测试 dup 一份拿着，服务器关掉自己那份之后它还在
    do {
        guard let fixture = NT4LedgerFixture("NT4 套接字账本夹具（接入套接字泄漏）") else { return }
        adopt(fixture)
        guard let accepted = nt4AcceptedDescriptor(listenerPort: fixture.port, forClient: fixture.client) else {
            check(false, "NT4 套接字账本夹具：找到服务器接入的那条套接字")
            return
        }
        let leaked = dup(accepted)
        let verdict = fixture.settle(limit: 1)
        check(!verdict.isClean && verdict.fixture.count == 1 && verdict.problem?.contains("127.0.0.1:\(fixture.port)") == true,
              "NT4 套接字账本：服务器接入的套接字泄漏时报出来，带着夹具端口（\(verdict.problem ?? "干净")）")
        injectionsClosed = close(leaked) == 0 && injectionsClosed
        check(fixture.ledger.settle(limit: 3).isClean, "NT4 套接字账本：泄漏的那份关掉之后判定回到干净")
    }

    // 3. 同样的泄漏，编号顶着基线里一个别人的套接字让出来的号：按 fd 号比对什么也看不出来
    do {
        let planted = SocketCompat.tcpSocket()
        guard let fixture = NT4LedgerFixture("NT4 套接字账本夹具（编号复用）") else {
            close(planted)
            return
        }
        adopt(fixture)
        guard let accepted = nt4AcceptedDescriptor(listenerPort: fixture.port, forClient: fixture.client) else {
            check(false, "NT4 套接字账本夹具：找到服务器接入的那条套接字")
            return
        }
        injectionsClosed = close(planted) == 0 && injectionsClosed   // 让出编号
        let leaked = dup2(accepted, planted)                          // 泄漏的套接字就顶在这个号上
        check(leaked == planted, "NT4 套接字账本夹具：泄漏的套接字确实顶着基线里的编号（得到 \(leaked)，让出的是 \(planted)）")
        let verdict = fixture.settle(limit: 1)
        check(!verdict.isClean && verdict.unattributed.isEmpty && verdict.fixture.count == 1,
              "NT4 套接字账本：编号被复用时没有「多出来的 fd 号」，夹具端口上那一个照样报出来（\(verdict.problem ?? "干净")）")
        injectionsClosed = close(leaked) == 0 && injectionsClosed
        check(fixture.ledger.settle(limit: 3).isClean, "NT4 套接字账本：泄漏的那份关掉之后判定回到干净")
    }

    // 4. 没绑地址的套接字泄漏：按端口认不出来，只能靠「基线之后新出现的 fd 号」
    do {
        guard let fixture = NT4LedgerFixture("NT4 套接字账本夹具（没绑地址的泄漏）") else { return }
        adopt(fixture)
        let stray = SocketCompat.tcpSocket()
        let verdict = fixture.settle(limit: 1)
        check(!verdict.isClean && verdict.fixture.isEmpty
              && verdict.unattributed.contains { $0.hasPrefix("fd \(stray)（") },
              "NT4 套接字账本：没绑地址的套接字泄漏时报成认不出归属的新描述符（\(verdict.problem ?? "干净")）")
        injectionsClosed = close(stray) == 0 && injectionsClosed
        check(fixture.ledger.settle(limit: 3).isClean, "NT4 套接字账本：泄漏的那份关掉之后判定回到干净")
    }

    // 5. 套接字晚一点才放，但在期限内放干净了：等到它放干净，不误报
    do {
        guard let fixture = NT4LedgerFixture("NT4 套接字账本夹具（晚一点才放干净）") else { return }
        adopt(fixture)
        guard let accepted = nt4AcceptedDescriptor(listenerPort: fixture.port, forClient: fixture.client) else {
            check(false, "NT4 套接字账本夹具：找到服务器接入的那条套接字")
            return
        }
        let leaked = dup(accepted)
        Thread.detachNewThread {                   // 最后一个拿着它的人 0.3 秒后才放手
            Thread.sleep(forTimeInterval: 0.3)
            close(leaked)
        }
        let verdict = fixture.settle()
        check(verdict.isClean,
              "NT4 套接字账本：套接字在期限内晚些放干净，等到它放干净为止，不误报（\(verdict.problem ?? "干净")）")
    }

    // 6. 别的子系统在取基线之后新开一个不是 IPv4 流式的套接字，并且一直开着到判定的时候：夹具造不出
    //    这种，不算泄漏。Linux 上新起的进程里 libdispatch 起工作线程时经 syslog 连 /dev/log 留下的
    //    AF_UNIX 数据报套接字就是这一种
    do {
        guard let fixture = NT4LedgerFixture("NT4 套接字账本夹具（别人新开的非 IPv4 流式套接字）") else { return }
        adopt(fixture)
        let syslogLike = socket(AF_UNIX, nt4DatagramSocketType, 0)     // 取基线之后才开，一直开着
        let datagram = socket(AF_INET, nt4DatagramSocketType, 0)
        check(syslogLike >= 0 && datagram >= 0, "NT4 套接字账本夹具：开得出 AF_UNIX 数据报和 IPv4 数据报套接字（\(syslogLike)、\(datagram)）")
        let verdict = fixture.settle(limit: 1)
        check(verdict.isClean,
              "NT4 套接字账本：取基线之后别人新开的非 IPv4 流式套接字还开着，不算泄漏（\(verdict.problem ?? "干净")）")
        check(verdict.unattributed.isEmpty
              && verdict.foreignNew.contains { $0.hasPrefix("fd \(syslogLike)（") }
              && verdict.foreignNew.contains { $0.hasPrefix("fd \(datagram)（") },
              "NT4 套接字账本：那两个记成别人的新套接字，只为诊断（\(verdict.foreignNew)）")
        if syslogLike >= 0 { injectionsClosed = close(syslogLike) == 0 && injectionsClosed }
        if datagram >= 0 { injectionsClosed = close(datagram) == 0 && injectionsClosed }
    }

    // 收尾：这份回归自己不留套接字
    let lingering = nt4OpenSocketDescriptors().filter { nt4IsOnFixturePort(Int32($0), fixturePorts) }
    check(injectionsClosed && lingering.isEmpty,
          "NT4 套接字账本：回归自己不留套接字（close 失败 \(injectionsClosed ? 0 : 1) 次，夹具端口上还挂着 \(lingering.sorted())）")
    #endif
}

/// 持续读一条连接，把收到的字节严格当成服务器帧流来解析：长度字段对不上、FIN 或 opcode 不对、
/// 载荷校验不过，都记一次错乱。出现第一处错乱之后就不再往下数（后面的字节都没有意义了），
/// 但继续把数据读走：否则对端写满缓冲后会一直卡着，测试本身就没有诊断可输出。
final class NT4StreamProbe: @unchecked Sendable {
    struct Stats {
        var frames = 0
        var corrupt = 0
        var firstCorruption = ""
        var bytes = 0
        var maxGap: TimeInterval = 0
        var eof = false
        var receiveError: Int32?
    }

    /// 测试里会发出的最大帧载荷；64 位长度读到比它还大的数，说明长度字段已经被写乱
    private static let maximumFrameBytes = 32 << 20
    private let sock: Int32
    private let validate: (Data) -> Bool
    private let lock = NSLock()
    private var stats = Stats()
    private var stopped = false
    private var finished = false
    private var lastArrival: Date?
    /// 起跑前先不读这么久：让内核缓冲写满，制造背压
    var initialPause: TimeInterval = 0

    init(sock: Int32, validate: @escaping (Data) -> Bool) {
        self.sock = sock
        self.validate = validate
    }

    func start() {
        let thread = Thread { [self] in loop() }
        thread.name = "matchsticks.driverstaion.tests.nt4-stream-probe"
        thread.start()
    }

    func snapshot() -> Stats { lock.lock(); defer { lock.unlock() }; return stats }

    private var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }

    /// 停止读取并等读线程退出；关闭套接字之前先调它，免得读线程撞上被复用的描述符
    func join(limit: TimeInterval) -> Bool {
        lock.lock(); stopped = true; lock.unlock()
        return nt4Wait(until: { [self] in isFinished }, limit: limit)
    }

    /// 等到连续 quiet 秒没有新帧（或到了 limit）再停，等读线程退出后返回统计
    func finish(quiet: TimeInterval, limit: TimeInterval) -> Stats {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            let seen = snapshot().frames
            let quietUntil = Date().addingTimeInterval(quiet)
            while Date() < quietUntil && !isFinished { Thread.sleep(forTimeInterval: 0.01) }
            if isFinished || snapshot().frames == seen { break }
        }
        _ = join(limit: 3)
        return snapshot()
    }

    private func loop() {
        if initialPause > 0 { Thread.sleep(forTimeInterval: initialPause) }
        var pending: [UInt8] = []
        var offset = 0
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            lock.lock(); let halt = stopped; lock.unlock()
            if halt { break }
            let received = SocketCompat.receive(sock, &chunk, chunk.count)
            if received == 0 {
                lock.lock(); stats.eof = true; lock.unlock()
                break
            }
            if received < 0 {
                let code = SocketCompat.lastError
                if SocketCompat.wouldBlock(code) { continue }   // 接收超时：这一刻没有新数据
                lock.lock(); stats.receiveError = code; lock.unlock()
                break
            }
            pending.append(contentsOf: chunk[0..<received])
            parse(&pending, offset: &offset, arrival: Date())
            if offset == pending.count {
                pending.removeAll(keepingCapacity: true); offset = 0
            } else if offset > 1 << 20 {
                pending.removeFirst(offset); offset = 0
            }
        }
        lock.lock(); finished = true; lock.unlock()
    }

    private func parse(_ buffer: inout [UInt8], offset: inout Int, arrival: Date) {
        while true {
            guard buffer.count - offset >= 2 else { return }
            let first = buffer[offset], second = buffer[offset + 1]
            var header = 2
            var length: Int
            switch second & 0x7F {
            case let seven where seven < 126:
                length = Int(seven)
            case 126:
                guard buffer.count - offset >= 4 else { return }
                length = Int(buffer[offset + 2]) << 8 | Int(buffer[offset + 3])
                header = 4
            default:
                guard buffer.count - offset >= 10 else { return }
                var extended: UInt64 = 0
                for index in 0..<8 { extended = extended << 8 | UInt64(buffer[offset + 2 + index]) }
                guard extended <= UInt64(Self.maximumFrameBytes) else {
                    corrupt("64 位长度 \(extended) 出现在第 \(snapshot().frames + 1) 帧")
                    return
                }
                length = Int(extended)
                header = 10
            }
            guard buffer.count - offset >= header + length else { return }
            // 服务器帧：FIN 置位、不带掩码，opcode 只会是文本（announce）或二进制
            let opcode = first & 0x0F
            guard first == 0x80 | opcode, opcode == 0x1 || opcode == 0x2 else {
                corrupt("第 \(snapshot().frames + 1) 帧的首字节是 \(String(format: "0x%02X", first))")
                return
            }
            let payload = Data(buffer[(offset + header) ..< (offset + header + length)])
            offset += header + length
            accept(payload, opcode: opcode, arrival: arrival)
        }
    }

    private func accept(_ payload: Data, opcode: UInt8, arrival: Date) {
        if let last = lastArrival, arrival.timeIntervalSince(last) > stats.maxGap {
            stats.maxGap = arrival.timeIntervalSince(last)
        }
        lastArrival = arrival
        stats.frames += 1
        stats.bytes += payload.count
        if opcode == 0x2 && !validate(payload) {
            corrupt("第 \(stats.frames) 帧的载荷与发出的不一致（\(payload.count) 字节）")
        }
    }

    private func corrupt(_ detail: String) {
        guard stats.corrupt == 0 else { return }
        stats.corrupt += 1
        stats.firstCorruption = detail
    }
}

/// 整帧载荷就是这一份常量填充的数据
private func nt4ConstantValueValidator(_ expected: Data) -> (Data) -> Bool {
    { payload in
        guard let records = (try? MsgPack.unpackAll(payload)) as? [[Any]], records.count == 1, records[0].count == 4
        else { return false }
        return records[0][3] as? Data == expected
    }
}

/// 带序号的原始值：前 4 字节是大端序号，第 5 字节是数据流编号，其余为 0
private func nt4TaggedValue(_ stream: UInt8, _ sequence: UInt32, bytes: Int) -> Data {
    var value = Data(count: bytes)
    value[0] = UInt8(sequence >> 24)
    value[1] = UInt8(sequence >> 16)
    value[2] = UInt8(sequence >> 8)
    value[3] = UInt8(sequence & 0xFF)
    value[4] = stream
    return value
}

/// 逐条数据流核对序号严格递增。set() 发出的是四元组 [id, ts, type, value]，
/// 机器人写入经服务器转发的是三元组 [id, ts, value]，两种都认
private final class NT4SequenceTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var next: [UInt8: UInt32] = [:]
    private var counts: [UInt8: Int] = [:]
    private var orderErrors = 0

    var errors: Int { lock.lock(); defer { lock.unlock() }; return orderErrors }

    func count(ofStream stream: UInt8) -> Int { lock.lock(); defer { lock.unlock() }; return counts[stream] ?? 0 }

    /// 帧完好、序号接得上才返回 true
    func check(_ payload: Data) -> Bool {
        guard let records = (try? MsgPack.unpackAll(payload)) as? [[Any]], records.count == 1,
              records[0].count == 3 || records[0].count == 4,
              let value = records[0].last as? Data, value.count >= 5 else { return false }
        let stream = value[4]
        let sequence = UInt32(value[0]) << 24 | UInt32(value[1]) << 16 | UInt32(value[2]) << 8 | UInt32(value[3])
        lock.lock(); defer { lock.unlock() }
        counts[stream, default: 0] += 1
        if let expected = next[stream], expected != sequence {
            orderErrors += 1
            return false
        }
        next[stream] = sequence &+ 1
        return true
    }
}

/// 订阅已经落地：服务器回的 announce 到了。这之后服务器的 set() 才会发给这条连接
private func nt4AwaitAnnounce(_ sock: Int32) -> Bool {
    SocketCompat.setReceiveTimeout(sock, seconds: 1)
    for _ in 0..<3 {
        guard let frame = NT4Server.readTestFrame(sock) else { return false }
        if frame.opcode == 0x1 { return true }
    }
    return false
}

/// 读到对端关闭为止；接收超时或出错都算「服务器没有关这条连接」
private func nt4DrainUntilEOF(_ sock: Int32, limit: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    var chunk = [UInt8](repeating: 0, count: 1 << 16)
    while Date() < deadline {
        let received = SocketCompat.receive(sock, &chunk, chunk.count)
        if received == 0 { return true }
        if received < 0 { return false }
    }
    return false
}

/// 旧实现下 set() 会一直卡在慢客户端的 send 上。到期服务器还没断开它，就由测试关掉慢连接让 set() 返回；
/// 这样断开不是服务器自己做的，断言照实记失败，但测试不会整个挂死。
private final class NT4SlowClientWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var fired = false
    var didFire: Bool { lock.lock(); defer { lock.unlock() }; return fired }

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }

    func arm(sock: Int32, server: NT4Server, after seconds: TimeInterval) {
        Thread { [self] in
            Thread.sleep(forTimeInterval: seconds)
            lock.lock(); let skip = cancelled; lock.unlock()
            guard !skip else { return }
            guard server.connectionCount >= 2 else { return }
            lock.lock(); fired = true; lock.unlock()
            SocketCompat.shutdownReadWrite(sock)
        }.start()
    }
}

/// 客户端 → 服务器的二进制帧（客户端帧必须掩码）
private func nt4SendMaskedBinary(_ sock: Int32, _ payload: Data) {
    var frame = Data([0x82, 0x80 | 126])
    frame.append(UInt8(payload.count >> 8)); frame.append(UInt8(payload.count & 0xFF))
    let mask: [UInt8] = [0x55, 0x66, 0x77, 0x88]
    frame.append(contentsOf: mask)
    for (index, byte) in payload.enumerated() { frame.append(byte ^ mask[index % 4]) }
    _ = SocketCompat.sendData(sock, frame)
}

/// 固定种子的 SplitMix64：压测里的随机时刻可以复现
private struct NT4SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// [0, bound)
    mutating func below(_ bound: UInt64) -> UInt64 { next() % bound }
}

// MARK: 慢客户端不拖住调用线程

func nt4SlowClientNeverBlocksCallerTests() {
    let frameBytes = 256 * 1024
    let server = NT4Server(port: 0)
    let logs = NT4BackpressureLogBox()
    server.onLog = logs.append
    server.start(loopbackOnly: true)
    server.publish(name: nt4BackpressureTopic, type: nt4BackpressureType)
    guard let healthy = nt4TestUpgradedClient(server, label: "NT4 慢客户端夹具（健康客户端）") else {
        server.stop()
        return
    }
    defer { SocketCompat.closeSocket(healthy.sock) }
    nt4TestSendFrame(healthy.sock, payload: nt4BackpressureSubscribe)
    guard let slow = nt4TestUpgradedClient(server, label: "NT4 慢客户端夹具（慢客户端）") else {
        server.stop()
        return
    }
    defer { SocketCompat.closeSocket(slow.sock) }
    nt4TestSendFrame(slow.sock, payload: nt4BackpressureSubscribe)
    // 两条订阅都确认落地（各读到自己的 announce）；慢客户端此后一个字节都不读
    guard nt4AwaitAnnounce(slow.sock), nt4AwaitAnnounce(healthy.sock) else {
        check(false, "NT4 慢客户端：两条订阅都被服务器处理")
        server.stop()
        return
    }

    let expected = Data(repeating: 0xA5, count: frameBytes)
    let probe = NT4StreamProbe(sock: healthy.sock, validate: nt4ConstantValueValidator(expected))
    SocketCompat.setReceiveTimeout(healthy.sock, seconds: 0, microseconds: 200_000)
    probe.start()
    let watchdog = NT4SlowClientWatchdog()
    watchdog.arm(sock: slow.sock, server: server, after: 5)

    // 模拟 50Hz 控制环：连续刷大帧，逐次计时
    let started = Date()
    var worst: TimeInterval = 0
    var calls = 0
    var droppedAfter: TimeInterval?
    while Date() < started.addingTimeInterval(7.5) {
        let began = Date()
        server.set(name: nt4BackpressureTopic, .raw(expected))
        worst = max(worst, Date().timeIntervalSince(began))
        calls += 1
        let elapsed = Date().timeIntervalSince(started)
        if droppedAfter == nil && server.connectionCount == 1 { droppedAfter = elapsed }
        if let droppedAfter, elapsed > droppedAfter + 1.5 { break }
        Thread.sleep(forTimeInterval: 0.005)   // 200Hz，比 50Hz 控制环更急
    }
    watchdog.cancel()
    let stats = probe.finish(quiet: 0.4, limit: 10)

    check(!watchdog.didFire,
          "NT4 慢客户端：服务器自己断开了慢客户端，不需要测试兜底（\(calls) 次 set，最慢一次 \(String(format: "%.3f", worst))s）")
    check(worst < 0.05,
          "NT4 慢客户端：set() 每次都在毫秒级返回（最慢一次 \(String(format: "%.3f", worst))s，共 \(calls) 次）")
    check(droppedAfter.map { $0 < 3.5 } == true,
          "NT4 慢客户端：慢客户端在 3.5 秒内被断开并移出连接表（\(droppedAfter.map { String(format: "%.2f", $0) } ?? "始终没有")s）")
    check(server.connectionCount == 1, "NT4 慢客户端：断开之后只剩健康客户端（\(server.connectionCount)）")
    SocketCompat.setReceiveTimeout(slow.sock, seconds: 0, microseconds: 400_000)
    check(nt4DrainUntilEOF(slow.sock, limit: 10),
          "NT4 慢客户端：慢客户端把缓冲读干净之后读到的是服务器的关闭")
    check(stats.corrupt == 0 && stats.receiveError == nil && !stats.eof,
          "NT4 慢客户端：健康客户端收到的每一帧都完好（\(stats.firstCorruption)）")
    check(stats.frames == calls,
          "NT4 慢客户端：健康客户端一帧不少地收到了全部 \(calls) 次更新（收到 \(stats.frames) 帧）")
    check(stats.maxGap < 1.0,
          "NT4 慢客户端：健康客户端全程持续收到更新，最长空档 \(String(format: "%.3f", stats.maxGap))s")
    let drops = nt4QueueFullLogs(logs.all) + nt4WriteFailureLogs(logs.all)
    check(!drops.isEmpty, "NT4 慢客户端：断开记了日志（\(logs.all.filter { $0.contains("NT4") }.suffix(3).joined(separator: " | "))）")
    server.stop()
}

// MARK: 默认连接数上限

func nt4DefaultClientCapTests() {
    let server = NT4Server(port: 0)
    server.start(loopbackOnly: true)
    server.publish(name: nt4BackpressureTopic, type: nt4BackpressureType)
    guard let endpoint = nt4ListeningEndpoint(server) else {
        check(false, "NT4 默认上限：监听真实启动")
        server.stop()
        return
    }
    var keepers: [Int32] = []
    for index in 0..<NT4Server.defaultMaxClients {
        guard let client = nt4TestUpgradedClient(server, label: "NT4 默认上限：第 \(index + 1) 个客户端") else {
            for sock in keepers { SocketCompat.closeSocket(sock) }
            server.stop()
            return
        }
        nt4TestSendFrame(client.sock, payload: nt4BackpressureSubscribe)
        keepers.append(client.sock)
    }
    defer { for sock in keepers { SocketCompat.closeSocket(sock) } }
    Thread.sleep(forTimeInterval: 0.1)
    server.set(name: nt4BackpressureTopic, .raw(Data([9, 9, 9])))
    // 第 1 个和最后一个客户端都收到了更新
    for (label, sock) in [("第 1 个", keepers[0]), ("最后一个", keepers[keepers.count - 1])] {
        var arrived = false
        for _ in 0..<4 {
            guard let frame = NT4Server.readTestFrame(sock), frame.opcode == 0x2 else { continue }
            arrived = (try? MsgPack.unpackAll(frame.payload)) as? [[Any]] != nil
            break
        }
        check(arrived, "NT4 默认上限：\(label)客户端在满员时照常收到更新")
    }

    var refusedByServerClose = 0
    var extras: [Int32] = []
    for index in 0..<2 {
        let extra = nt4TestConnect("127.0.0.1", port: endpoint.port)
        guard extra >= 0 else { check(false, "NT4 默认上限：第 \(NT4Server.defaultMaxClients + 1 + index) 条连接建立"); continue }
        extras.append(extra)
        var byte: UInt8 = 0
        if SocketCompat.receive(extra, &byte, 1) == 0 { refusedByServerClose += 1 }
    }
    for sock in extras { SocketCompat.closeSocket(sock) }
    check(refusedByServerClose == 2,
          "NT4 默认上限：第 \(NT4Server.defaultMaxClients + 1)、\(NT4Server.defaultMaxClients + 2) 条连接被服务器立即关闭（收到 \(refusedByServerClose)/2 个关闭）")
    check(server.connectionCount == NT4Server.defaultMaxClients,
          "NT4 默认上限：连接表停在 \(NT4Server.defaultMaxClients)（\(server.connectionCount)）")
    server.stop()
}

// MARK: 多生产者并发写严格串行

func nt4ConcurrentWritersSerializeTests() {
    let frameBytes = 64 * 1024
    let perProducer = 75
    // 队列开大到能装下整个突发：观察者 A 暂停期间它的帧全在队列里排队，不该被断开
    let server = NT4Server(port: 0, outboundByteLimit: 32 << 20, outboundFrameLimit: 2048)
    server.start(loopbackOnly: true)
    server.publish(name: nt4BackpressureTopic, type: nt4BackpressureType)
    // 每个观察者各自一条流、各自一个序号核对器
    var viewers: [(sock: Int32, probe: NT4StreamProbe, tracker: NT4SequenceTracker)] = []
    for (label, pause) in [("暂停 0.3 秒的观察者", 0.3), ("一直读的观察者", 0.0)] {
        guard let viewer = nt4TestUpgradedClient(server, label: "NT4 并发写夹具（\(label)）") else {
            for viewer in viewers { SocketCompat.closeSocket(viewer.sock) }
            server.stop()
            return
        }
        nt4TestSendFrame(viewer.sock, payload: nt4BackpressureSubscribe)
        // 订阅确认落地之后才开始灌，否则第一帧可能赶在订阅前头
        guard nt4AwaitAnnounce(viewer.sock) else {
            check(false, "NT4 并发写夹具（\(label)）：订阅被服务器处理")
            SocketCompat.closeSocket(viewer.sock)
            for viewer in viewers { SocketCompat.closeSocket(viewer.sock) }
            server.stop()
            return
        }
        SocketCompat.setReceiveTimeout(viewer.sock, seconds: 0, microseconds: 200_000)
        let tracker = NT4SequenceTracker()
        let probe = NT4StreamProbe(sock: viewer.sock, validate: tracker.check)
        probe.initialPause = pause     // 先不读，让内核缓冲写满，逼出并发写
        probe.start()
        viewers.append((viewer.sock, probe, tracker))
    }
    defer { for viewer in viewers { SocketCompat.closeSocket(viewer.sock) } }

    let group = DispatchGroup()
    for producer in 0..<4 {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for sequence in 0..<perProducer {
                server.set(name: nt4BackpressureTopic,
                            .raw(nt4TaggedValue(UInt8(0xA0 + producer), UInt32(sequence), bytes: frameBytes)))
            }
            group.leave()
        }
    }
    let producersDone = group.wait(timeout: .now() + 20) == .success
    if !producersDone {
        // set() 不该被对端不读卡住。到这儿还没返回就是被卡住了：关掉连接让生产者返回，测试才能带着诊断退出
        for viewer in viewers { SocketCompat.shutdownReadWrite(viewer.sock) }
        _ = group.wait(timeout: .now() + 10)
    }

    for (index, viewer) in viewers.enumerated() {
        let stats = viewer.probe.finish(quiet: 0.5, limit: 25)
        check(stats.corrupt == 0 && viewer.tracker.errors == 0,
              "NT4 并发写：观察者 \(index + 1) 收到的 4 路帧流零错乱（\(stats.firstCorruption)，乱序 \(viewer.tracker.errors)）")
        check(stats.eof == false && stats.receiveError == nil, "NT4 并发写：观察者 \(index + 1) 的读端没有碰到关闭或读错误")
        check(stats.frames == 4 * perProducer,
              "NT4 并发写：观察者 \(index + 1) 收到的 \(4 * perProducer) 帧全部按帧边界送达（收到 \(stats.frames) 帧）")
    }
    check(producersDone, "NT4 并发写：4 个生产者在 20 秒内全部返回，set() 没有被不读的对端卡住")
    server.stop()
}

// MARK: 反向验证的注入开关
//
// 「被拒连接的描述符全部释放」与「收尾后不留套接字」两条判定嵌在 nt4ClientCapTests 里。用例自己通过，说明不了它
// 认得出真泄漏，也说明不了它不会把别人的套接字当成泄漏。nt4ClientCapLeakDetectionTests 在子进程里设这个环境变量，
// 带着注入重跑一遍；正常全量不设，什么都不注入。

let nt4ClientCapFaultEnvironment = "MATCHSTICKS_DRIVER_STAION_NT4_CLIENT_CAP_FAULT"

enum NT4ClientCapFault: String {
    /// 基线里混进一个别人的套接字，用例中途它正常关掉：不是泄漏（#283 的第一种误判）
    case foreignClose = "foreign-close"
    /// 比对之前别的子系统新开一个套接字，一直开到比对那一刻：中段那一条不该报（#283 的第二种误判）
    case foreignOpen = "foreign-open"
    /// 被拒连接的描述符泄漏：测试把被拒那条连接自己这一端 dup 一份留着，原份关掉之后它还在
    case leakedRefused = "leaked-refused"
    /// 服务器接入的套接字泄漏，编号还顶着基线里一个别人的套接字让出来的号：收尾那一条要报出来
    case leakedReused = "leaked-reused"
}

// MARK: 可注入的连接数上限：拒绝、不漏描述符、腾出名额后恢复

func nt4ClientCapTests() {
    let fault = ProcessInfo.processInfo.environment[nt4ClientCapFaultEnvironment].flatMap(NT4ClientCapFault.init(rawValue:))
    let server = NT4Server(port: 0, maxClients: 2)
    let logs = NT4BackpressureLogBox()
    server.onLog = logs.append
    #if !os(Windows)
    // 有没有泄漏按归属记账（#277 的账本）：夹具自己的套接字按端口认，不看编号；基线里有、这期间关掉的是别人的收尾。
    // 反向验证的注入（只有子进程里设了环境变量才发生）：取基线之前先种下一个「别人的」套接字，让它进基线。
    // planted / leaked / stray 都是测试自己拿着的描述符，无论从哪条路退出都收掉
    var planted: Int32 = fault == .foreignClose || fault == .leakedReused ? SocketCompat.tcpSocket() : -1
    let plantedNumber = planted
    var leaked: Int32 = -1
    var stray: Int32 = -1
    var injectionsClosed = true
    defer { for fd in [planted, leaked, stray] where fd >= 0 { close(fd) } }
    var ledger = NT4FixtureSocketLedger()
    #endif
    server.start(loopbackOnly: true)
    server.publish(name: nt4BackpressureTopic, type: nt4BackpressureType)
    guard let endpoint = nt4ListeningEndpoint(server) else {
        check(false, "NT4 连接上限：监听真实启动")
        server.stop()
        return
    }
    #if !os(Windows)
    ledger.track(port: endpoint.port)
    #endif
    var keepers: [Int32] = []
    defer { for sock in keepers { SocketCompat.closeSocket(sock) } }
    for index in 0..<2 {
        guard let client = nt4TestUpgradedClient(server, label: "NT4 连接上限：第 \(index + 1) 个客户端") else {
            server.stop()
            return
        }
        nt4TestSendFrame(client.sock, payload: nt4BackpressureSubscribe)
        keepers.append(client.sock)
    }
    check(server.connectionCount == 2, "NT4 连接上限：两个客户端都登记在册（\(server.connectionCount)）")
    #if !os(Windows)
    // 监听 1 个、服务器接入的 2 条、测试手里的 2 个，此刻都开着。记下夹具端口上的样子：被拒的连接当场关掉之后，
    // 要回到一模一样。只看夹具端口，别的子系统在这期间开开关关的套接字不进来
    let beforeRefusals = ledger.onFixturePort()
    func count(_ role: NT4FixtureSocket.Role, _ sockets: [NT4FixtureSocket]) -> Int { sockets.filter { $0.role == role }.count }
    check(beforeRefusals.count == 5 && count(.listening, beforeRefusals) == 1 && count(.accepted, beforeRefusals) == 2
          && count(.client, beforeRefusals) == 2,
          "NT4 连接上限：夹具端口上认得出监听 1 个、服务器接入的 2 条、测试手里的 2 个（\(beforeRefusals)）")
    if fault == .foreignOpen { stray = SocketCompat.tcpSocket() }    // 别的子系统在这之后新开一个，一直开到比对那一刻
    #endif

    // 第 3、4 条连接：当场被关
    var extras: [Int32] = []
    var closedByServer = 0
    var slowestRefusal: TimeInterval = 0
    for index in 0..<2 {
        let extra = nt4TestConnect("127.0.0.1", port: endpoint.port)
        guard extra >= 0 else { check(false, "NT4 连接上限：第 \(3 + index) 条连接建立"); continue }
        extras.append(extra)
        #if !os(Windows)
        if fault == .leakedRefused, index == 0 { leaked = dup(extra) }   // 被拒的这条连接，测试把自己这一端 dup 一份留着
        #endif
        var byte: UInt8 = 0
        let began = Date()
        let received = SocketCompat.receive(extra, &byte, 1)
        slowestRefusal = max(slowestRefusal, Date().timeIntervalSince(began))
        if received == 0 { closedByServer += 1 }
    }
    for sock in extras { SocketCompat.closeSocket(sock) }
    check(closedByServer == 2 && slowestRefusal < 0.9,
          "NT4 连接上限：第 3、4 条连接被服务器立即关闭（\(closedByServer)/2，最慢一次 \(String(format: "%.3f", slowestRefusal))s）")
    check(server.connectionCount == 2, "NT4 连接上限：被拒的连接不占名额（连接表 \(server.connectionCount)）")
    #if !os(Windows)
    // 被拒的连接当场关掉之后，夹具端口上回到拒绝之前的样子。按地址样子比，不看编号：多出来的那一个换什么编号都藏不住。
    // 注入时等的是一件不会发生的事，0.5 秒就够
    let settled = nt4Wait(until: { ledger.onFixturePort() == beforeRefusals }, limit: fault == nil ? 3 : 0.5)
    let afterRefusals = ledger.onFixturePort()
    check(settled,
          "NT4 连接上限：被拒连接的描述符全部释放，夹具端口上回到拒绝之前的样子（多出 \(afterRefusals.filter { !beforeRefusals.contains($0) })，少了 \(beforeRefusals.filter { !afterRefusals.contains($0) })）")
    if stray >= 0 { injectionsClosed = close(stray) == 0 && injectionsClosed; stray = -1 }
    if fault == .leakedRefused, leaked >= 0 {                         // 中段那一条记完就清掉，收尾那一条才只看服务器自己的
        injectionsClosed = close(leaked) == 0 && injectionsClosed
        leaked = -1
    }
    if fault == .foreignClose {                                      // 「别人的」套接字这时才收尾，像前一个用例的异步关闭
        injectionsClosed = close(planted) == 0 && injectionsClosed
        planted = -1
    }
    if fault == .leakedReused, let accepted = nt4AcceptedDescriptor(listenerPort: endpoint.port, forClient: keepers[1]) {
        injectionsClosed = close(planted) == 0 && injectionsClosed   // 种下的那个让出编号
        leaked = dup2(accepted, planted)                             // 服务器接入的这条套接字，测试 dup 一份顶在这个号上
        planted = -1
    }
    #endif
    let refusals = nt4RefusalLogs(logs.all)
    check(refusals.count == 1, "NT4 连接上限：两次拒绝只记一条限频日志（\(refusals.count) 条）")

    // 拔掉一个旧连接：名额腾出来，新连接就能进来
    SocketCompat.closeSocket(keepers.removeFirst())
    guard nt4Wait(until: { server.connectionCount == 1 }, limit: 3) else {
        check(false, "NT4 连接上限：旧连接断开后连接表降到 1（\(server.connectionCount)）")
        server.stop()
        return
    }
    guard let newcomer = nt4TestUpgradedClient(server, label: "NT4 连接上限：腾出名额后的新客户端") else {
        server.stop()
        return
    }
    nt4TestSendFrame(newcomer.sock, payload: nt4BackpressureSubscribe)
    keepers.append(newcomer.sock)
    Thread.sleep(forTimeInterval: 0.1)
    check(server.connectionCount == 2, "NT4 连接上限：腾出名额后新连接恢复接入（连接表 \(server.connectionCount)）")
    server.set(name: nt4BackpressureTopic, .raw(Data([7, 7, 7])))
    for (label, sock) in [("留下的旧连接", keepers[0]), ("新进来的连接", keepers[1])] {
        var arrived = false
        for _ in 0..<4 {
            guard let frame = NT4Server.readTestFrame(sock), frame.opcode == 0x2 else { continue }
            arrived = (try? MsgPack.unpackAll(frame.payload)) as? [[Any]] != nil
            break
        }
        check(arrived, "NT4 连接上限：\(label)照常收到更新")
    }

    for sock in keepers { SocketCompat.closeSocket(sock) }
    keepers.removeAll()
    server.stop()
    check(nt4Wait(until: { server.writerThreadCountForTest == 0 }, limit: 3),
          "NT4 连接上限：stop() 之后写线程全部退出（剩 \(server.writerThreadCountForTest)）")
    #if !os(Windows)
    // 收尾：夹具端口上一个不剩，取基线之后也没有新 fd 号留下来。别人的套接字在这期间关掉，只进诊断文字
    let verdict = ledger.settle(limit: fault == nil ? 3 : 0.5)
    check(verdict.isClean, "NT4 连接上限：收尾后夹具的套接字全部放掉（\(verdict.problem ?? "干净")）")
    if fault == .foreignClose {
        check(verdict.released.contains { $0.hasPrefix("fd \(plantedNumber)（") },
              "NT4 连接上限（反向验证）：基线里那个别人的套接字记成别人的收尾，不算泄漏（\(verdict.released)）")
    }
    if leaked >= 0 { injectionsClosed = close(leaked) == 0 && injectionsClosed; leaked = -1 }   // 判定记完就清掉，不给后面的用例留东西
    if fault != nil {
        // 按 close() 当时的返回值记，不按 fd 号事后回查：号早就分给别的套接字了
        check(injectionsClosed, "NT4 连接上限（反向验证）：注入用的套接字都关掉了")
    }
    #endif
}

// MARK: 反向验证：连接数上限用例的「零残留」判定不误报，也不漏报

#if !os(Windows)
/// 带注入开关在子进程里跑连接数上限用例，返回 (退出码, 失败清单)
private func nt4RunClientCapWithFault(_ fault: NT4ClientCapFault) -> (status: Int32, failures: [String]) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    var environment = ProcessInfo.processInfo.environment
    environment["MATCHSTICKS_DRIVER_STAION_TEST_ONLY"] = "nt4ClientCap"
    environment[nt4ClientCapFaultEnvironment] = fault.rawValue
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return (-1, ["子进程启动失败：\(error)"])
    }
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let failures = text.split(separator: "\n").filter { $0.hasPrefix("  ✗ ") }.map(String.init)
    return (process.terminationStatus, failures)
}
#endif

func nt4ClientCapLeakDetectionTests() {
    #if !os(Windows)
    // 基线里别人的套接字在用例中途正常关掉：不是泄漏，用例照常通过
    let foreignClose = nt4RunClientCapWithFault(.foreignClose)
    check(foreignClose.status == 0 && foreignClose.failures.isEmpty,
          "NT4 连接上限判定：基线里别人的套接字在用例中途关掉，不算泄漏（退出码 \(foreignClose.status)\(foreignClose.failures.isEmpty ? "" : "：" + foreignClose.failures.joined(separator: " | "))）")
    // 比对之前别的子系统新开一个套接字，一直开到比对那一刻：中段那一条不该报
    let foreignOpen = nt4RunClientCapWithFault(.foreignOpen)
    check(foreignOpen.status == 0 && foreignOpen.failures.isEmpty,
          "NT4 连接上限判定：比对之前别人新开一个套接字并一直开着，中段那一条不报（退出码 \(foreignOpen.status)\(foreignOpen.failures.isEmpty ? "" : "：" + foreignOpen.failures.joined(separator: " | "))）")
    // 被拒连接的描述符泄漏：中段那一条要报出来，而且只报这一处
    let leakedRefused = nt4RunClientCapWithFault(.leakedRefused)
    check(leakedRefused.status == 1 && leakedRefused.failures.count == 1 && leakedRefused.failures[0].contains("被拒连接的描述符全部释放"),
          "NT4 连接上限判定：被拒连接的描述符泄漏，中段那一条报出来，而且只报这一处（退出码 \(leakedRefused.status)：\(leakedRefused.failures.joined(separator: " | "))）")
    // 服务器接入的套接字真泄漏，编号还顶着基线里的号：收尾那一条要报出来，而且只报这一处
    let leakedReused = nt4RunClientCapWithFault(.leakedReused)
    check(leakedReused.status == 1 && leakedReused.failures.count == 1 && leakedReused.failures[0].contains("夹具端口上还挂着 1 个套接字"),
          "NT4 连接上限判定：服务器接入的套接字泄漏、编号顶着基线里的号，收尾那一条照样报出来（退出码 \(leakedReused.status)：\(leakedReused.failures.joined(separator: " | "))）")
    #endif
}

// MARK: 写超时断开
//
// 队列上限开到 64 MiB，远大于这里发出的总量：不读数据的客户端不可能因为溢出被断开，
// 只能是它的写线程在 send 上等满 1 秒超时。

func nt4SendTimeoutDropTests() {
    let frameBytes = 1 << 20
    let totalFrames = 32
    let server = NT4Server(port: 0, outboundByteLimit: 64 << 20, outboundFrameLimit: 4096, sendTimeoutSeconds: 1)
    let logs = NT4BackpressureLogBox()
    server.onLog = logs.append
    server.start(loopbackOnly: true)
    server.publish(name: nt4BackpressureTopic, type: nt4BackpressureType)
    guard let healthy = nt4TestUpgradedClient(server, label: "NT4 写超时夹具（健康客户端）"),
          let slow = nt4TestUpgradedClient(server, label: "NT4 写超时夹具（不读的客户端）") else {
        server.stop()
        return
    }
    defer { SocketCompat.closeSocket(slow.sock) }
    nt4TestSendFrame(healthy.sock, payload: nt4BackpressureSubscribe)
    nt4TestSendFrame(slow.sock, payload: nt4BackpressureSubscribe)
    // 两条订阅都确认落地（各读到自己的 announce）；不读的那个此后再不读
    guard nt4AwaitAnnounce(slow.sock), nt4AwaitAnnounce(healthy.sock) else {
        check(false, "NT4 写超时：两条订阅都被服务器处理")
        SocketCompat.closeSocket(healthy.sock)
        server.stop()
        return
    }

    let expected = Data(repeating: 0x5A, count: frameBytes)
    let probe = NT4StreamProbe(sock: healthy.sock, validate: nt4ConstantValueValidator(expected))
    SocketCompat.setReceiveTimeout(healthy.sock, seconds: 0, microseconds: 200_000)
    probe.start()

    // 连发 32 MiB：任何平台的回环缓冲都装不下，写线程必然在 send 上等住
    let started = Date()
    var worst: TimeInterval = 0
    var sent = 0
    while sent < totalFrames {
        let began = Date()
        server.set(name: nt4BackpressureTopic, .raw(expected))
        worst = max(worst, Date().timeIntervalSince(began))
        sent += 1
    }
    var droppedAfter: TimeInterval? = server.connectionCount == 1 ? Date().timeIntervalSince(started) : nil
    if droppedAfter == nil, nt4Wait(until: { server.connectionCount == 1 }, limit: 6) {
        droppedAfter = Date().timeIntervalSince(started)
    }
    let stats = probe.finish(quiet: 0.4, limit: 20)
    defer { SocketCompat.closeSocket(healthy.sock) }

    check(worst < 0.05,
          "NT4 写超时：set() 每次都在毫秒级返回（最慢一次 \(String(format: "%.3f", worst))s，共 \(sent) 次）")
    // 等够大约一个发送超时才断：说明是 send 到期，不是别的原因
    check(droppedAfter.map { $0 >= 0.8 && $0 < 8 } == true,
          "NT4 写超时：不读的客户端在发送超时到期后被断开（\(droppedAfter.map { String(format: "%.2f", $0) } ?? "始终没有")s）")
    check(server.connectionCount == 1, "NT4 写超时：断开之后只剩健康客户端（\(server.connectionCount)）")
    let failures = nt4WriteFailureLogs(logs.all)
    check(failures.count == 1 && nt4QueueFullLogs(logs.all).isEmpty,
          "NT4 写超时：记了一条写失败日志、没有队列溢出日志（\(failures.count) / \(nt4QueueFullLogs(logs.all).count)）")
    check(stats.corrupt == 0 && stats.receiveError == nil && !stats.eof && stats.frames == sent,
          "NT4 写超时：健康客户端完好地收到了全部 \(sent) 帧（\(stats.firstCorruption)，收到 \(stats.frames)）")
    SocketCompat.setReceiveTimeout(slow.sock, seconds: 0, microseconds: 400_000)
    check(nt4DrainUntilEOF(slow.sock, limit: 15), "NT4 写超时：不读的客户端把缓冲读干净之后读到的是服务器的关闭")
    check(nt4Wait(until: { server.writerThreadCountForTest == 1 }, limit: 3),
          "NT4 写超时：被断开的连接的写线程退出了（剩 \(server.writerThreadCountForTest)）")
    server.stop()
}

// MARK: 出站队列溢出断开
//
// 发送超时给到 5 秒、队列只有 512 KiB：不读的客户端在写超时之前很久就该因为队列满被断开。

func nt4QueueOverflowDropTests() {
    let frameBytes = 64 * 1024
    let server = NT4Server(port: 0, outboundByteLimit: 512 << 10, outboundFrameLimit: 1024, sendTimeoutSeconds: 5)
    let logs = NT4BackpressureLogBox()
    server.onLog = logs.append
    server.start(loopbackOnly: true)
    server.publish(name: nt4BackpressureTopic, type: nt4BackpressureType)
    guard let healthy = nt4TestUpgradedClient(server, label: "NT4 队列溢出夹具（健康客户端）"),
          let slow = nt4TestUpgradedClient(server, label: "NT4 队列溢出夹具（不读的客户端）") else {
        server.stop()
        return
    }
    defer { SocketCompat.closeSocket(slow.sock) }
    nt4TestSendFrame(healthy.sock, payload: nt4BackpressureSubscribe)
    nt4TestSendFrame(slow.sock, payload: nt4BackpressureSubscribe)
    // 两条订阅都确认落地（各读到自己的 announce）；不读的那个此后再不读
    guard nt4AwaitAnnounce(slow.sock), nt4AwaitAnnounce(healthy.sock) else {
        check(false, "NT4 队列溢出：两条订阅都被服务器处理")
        SocketCompat.closeSocket(healthy.sock)
        server.stop()
        return
    }

    let expected = Data(repeating: 0xC3, count: frameBytes)
    let probe = NT4StreamProbe(sock: healthy.sock, validate: nt4ConstantValueValidator(expected))
    SocketCompat.setReceiveTimeout(healthy.sock, seconds: 0, microseconds: 200_000)
    probe.start()

    // 每 2 毫秒一帧。回环缓冲最多吃掉十几 MiB，之后每帧都堆在队列里：512 帧足够把 512 KiB 的队列撑爆。
    // 持续在读的健康客户端队列上限相同，但不节流的话它被调度走几毫秒也会堆满，所以留出余量
    let started = Date()
    var worst: TimeInterval = 0
    var sent = 0
    var droppedAfter: TimeInterval?
    while sent < 512 && Date() < started.addingTimeInterval(8) {
        let began = Date()
        server.set(name: nt4BackpressureTopic, .raw(expected))
        worst = max(worst, Date().timeIntervalSince(began))
        sent += 1
        if server.connectionCount == 1 { droppedAfter = Date().timeIntervalSince(started); break }
        Thread.sleep(forTimeInterval: 0.002)
    }
    let stats = probe.finish(quiet: 0.4, limit: 15)
    defer { SocketCompat.closeSocket(healthy.sock) }

    check(worst < 0.05,
          "NT4 队列溢出：set() 每次都在毫秒级返回（最慢一次 \(String(format: "%.3f", worst))s，共 \(sent) 次）")
    check(droppedAfter.map { $0 < 3 } == true,
          "NT4 队列溢出：不读的客户端在写超时之前就因队列满被断开（第 \(sent) 次 set，\(droppedAfter.map { String(format: "%.2f", $0) } ?? "始终没有")s）")
    check(server.connectionCount == 1, "NT4 队列溢出：断开之后只剩健康客户端（\(server.connectionCount)）")
    let overflows = nt4QueueFullLogs(logs.all)
    check(overflows.count == 1 && nt4WriteFailureLogs(logs.all).isEmpty,
          "NT4 队列溢出：记了一条队列已满日志、没有写失败日志（\(overflows.count) / \(nt4WriteFailureLogs(logs.all).count)）")
    check(stats.corrupt == 0 && stats.receiveError == nil && !stats.eof && stats.frames == sent,
          "NT4 队列溢出：健康客户端完好地收到了全部 \(sent) 帧（\(stats.firstCorruption)，收到 \(stats.frames)）")
    SocketCompat.setReceiveTimeout(slow.sock, seconds: 0, microseconds: 400_000)
    check(nt4DrainUntilEOF(slow.sock, limit: 10), "NT4 队列溢出：不读的客户端把缓冲读干净之后读到的是服务器的关闭")
    check(nt4Wait(until: { server.writerThreadCountForTest == 1 }, limit: 3),
          "NT4 队列溢出：被断开的连接的写线程退出了（剩 \(server.writerThreadCountForTest)）")
    server.stop()
}

// MARK: 写压测：并发 set / publish / forward，叠加暂停读取、随机断开与 stop()
//
// 第 5 个观察者先暂停读取：它的内核缓冲被写满之后，两个生产者会同时卡在写它这条连接上——
// 旧实现在这一刻各写各的，字节流交错，set() 也跟着卡住。其余观察者持续读，随机被拔掉 0–2 个；
// 流量进行中 stop()。

/// 多个线程记录的最大值
private final class NT4PeakBox: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: TimeInterval = 0
    var value: TimeInterval { lock.lock(); defer { lock.unlock() }; return peak }
    func record(_ sample: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        peak = max(peak, sample)
    }
}

// MARK: 反向验证的注入开关
//
// 「零残留套接字」的判定嵌在压测循环里。压测自己通过，说明不了它还认得出真泄漏，也说明不了它不会把
// 别人的套接字当成泄漏。nt4WriterLeakDetectionTests 在子进程里设这个环境变量，带着注入重跑一轮压测；
// 正常全量不设，压测照常跑 6 轮、什么都不注入。

let nt4WriterStressFaultEnvironment = "MATCHSTICKS_DRIVER_STAION_NT4_WRITER_STRESS_FAULT"

enum NT4WriterStressFault: String {
    /// 基线里混进一个别人的套接字，压测期间它正常关掉：不是泄漏（#277 的误判现场）
    case foreignClose = "foreign-close"
    /// 服务器接入观察者的那条套接字泄漏：测试 dup 一份拿着，服务器关掉自己那份之后它还在。
    /// 这一份顶在基线里那个套接字的编号上，按编号比对的判定看不出多出来
    case leakedAccepted = "leaked-accepted"
}

#if !os(Windows)
/// 服务器接入某条测试客户端连接的那个描述符：本地端口是监听端口，对端是这条客户端
private func nt4AcceptedDescriptor(listenerPort: UInt16, forClient client: Int32) -> Int32? {
    guard let local = SocketCompat.localAddress(client) else { return nil }
    let clientPort = SocketCompat.port(of: local)
    for fd in nt4OpenSocketDescriptors() {
        guard let address = SocketCompat.localAddress(Int32(fd)), SocketCompat.port(of: address) == listenerPort,
              let peer = SocketCompat.peerAddress(Int32(fd)), SocketCompat.port(of: peer) == clientPort else { continue }
        return Int32(fd)
    }
    return nil
}
#endif

func nt4WriterStressTests() {
    let fault = ProcessInfo.processInfo.environment[nt4WriterStressFaultEnvironment].flatMap(NT4WriterStressFault.init(rawValue:))
    let rounds = fault == nil ? 6 : 1     // 注入只落在第 1 轮：反向验证的子进程跑 1 轮就够
    // 不节流：两个生产者一口气灌出 32 MiB（2 × 512 帧 × 32 KiB），足以写满回环缓冲，
    // 生产者（旧实现）必然卡在暂停的观察者身上
    let frameBytes = 32 * 1024
    let framesPerProducer = 512
    // 观察者订阅 /Stress/ 前缀；set 的流量与机器人的转发都在这个前缀下，观察者两条都收得到
    let stressTopic = "/Stress/Control"
    let stressSubscribe = Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"/Stress/\"],\"subuid\":9,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8)
    let robotPublish = Data("[{\"method\":\"publish\",\"params\":{\"name\":\"/Stress/Robot\",\"pubuid\":42,\"type\":\"raw\",\"properties\":{}}}]".utf8)
    #if !os(Windows)
    // 反向验证先种下一个「别人的」套接字，让它进第 1 轮的基线；planted / leaked 都是测试自己拿着的描述符
    var planted: Int32 = fault == nil ? -1 : SocketCompat.tcpSocket()
    var leaked: Int32 = -1
    var injectionsClosed = true
    #endif
    var corruption = 0
    var orderErrors = 0
    var deliveredFrames = 0
    var pausedViewerFrames = 0
    var forwardedFrames = 0
    var slowestStop: TimeInterval = 0
    var uncleanRounds: [String] = []
    var slowProducers = 0
    let slowestSet = NT4PeakBox()
    var random = NT4SeededRandom(seed: 0x4E54_2026_1206)

    for round in 0..<rounds {
        let roundLabel = "NT4 写压测第 \(round + 1) 轮"
        #if !os(Windows)
        // 基线逐轮取：上一轮收尾时还在的别人的套接字，不带到下一轮去比
        var ledger = NT4FixtureSocketLedger()
        #endif
        // 队列要装得下暂停观察者的全部流量（32 MiB），它才不会因为暂停被断开
        let server = NT4Server(port: 0, outboundByteLimit: 64 << 20, outboundFrameLimit: 4096)
        server.start(loopbackOnly: true)
        server.publish(name: stressTopic, type: nt4BackpressureType)
        #if !os(Windows)
        ledger.track(port: nt4ListeningEndpoint(server)?.port ?? 0)
        #endif
        // 每个观察者各自一条流、各自一个序号核对器
        var viewers: [(sock: Int32, probe: NT4StreamProbe, tracker: NT4SequenceTracker, closedByTest: Bool)] = []
        for index in 0..<5 {
            guard let viewer = nt4TestUpgradedClient(server, label: "\(roundLabel)：观察者 \(index + 1)") else { break }
            nt4TestSendFrame(viewer.sock, payload: stressSubscribe)
            SocketCompat.setReceiveTimeout(viewer.sock, seconds: 0, microseconds: 200_000)
            let tracker = NT4SequenceTracker()
            let probe = NT4StreamProbe(sock: viewer.sock, validate: tracker.check)
            if index == 4 { probe.initialPause = 0.25 }
            probe.start()
            viewers.append((viewer.sock, probe, tracker, false))
        }
        // 「机器人」：发布 /Stress/Robot 之后连发值，服务器把它们转发给观察者（forward 路径）
        let robot = nt4TestUpgradedClient(server, label: "\(roundLabel)：机器人")
        if let robot { nt4TestSendFrame(robot.sock, payload: robotPublish) }
        let robotSock: Int32 = robot?.sock ?? -1
        #if !os(Windows)
        if fault == .leakedAccepted, round == 0, let first = viewers.first,
           let accepted = nt4AcceptedDescriptor(listenerPort: nt4ListeningEndpoint(server)?.port ?? 0, forClient: first.sock) {
            injectionsClosed = close(planted) == 0 && injectionsClosed   // 种下的那个让出编号
            leaked = dup2(accepted, planted)                             // 泄漏的套接字就顶在这个号上
            planted = -1
        }
        #endif
        Thread.sleep(forTimeInterval: 0.05)   // 订阅与发布都落地之后才开始灌

        let group = DispatchGroup()
        for producer in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for sequence in 0..<framesPerProducer {
                    let began = Date()
                    server.set(name: stressTopic,
                                .raw(nt4TaggedValue(UInt8(0xA0 + producer), UInt32(sequence), bytes: frameBytes)))
                    slowestSet.record(Date().timeIntervalSince(began))
                }
                group.leave()
            }
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for index in 0..<60 {
                server.publish(name: "/Stress/Announced/\(index)", type: "raw")
                Thread.sleep(forTimeInterval: 0.01)
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            if robotSock >= 0 {
                for sequence in 0..<300 {
                    let value = nt4TaggedValue(0xB0, UInt32(sequence), bytes: 300)
                    nt4SendMaskedBinary(robotSock, MsgPack.pack([Int64(42), Int64(sequence), Int(5), value] as [Any]))
                    Thread.sleep(forTimeInterval: 0.002)   // 约 0.6 秒，和 stop() 撞在一起
                }
            }
            group.leave()
        }

        // 流量进行中，随机时刻从前 4 个观察者里拔掉 0–2 个（暂停的那个留着制造背压），再在随机时刻 stop()
        let disconnects = Int(random.below(3))
        for _ in 0..<disconnects {
            Thread.sleep(forTimeInterval: 0.03 + Double(random.below(150)) / 1000)
            let candidates = viewers.indices.filter { $0 < 4 && !viewers[$0].closedByTest }
            guard !candidates.isEmpty else { break }
            let index = candidates[Int(random.below(UInt64(candidates.count)))]
            corruption += viewers[index].probe.snapshot().corrupt
            _ = viewers[index].probe.join(limit: 1)   // 先让读线程退出，再关套接字
            viewers[index].closedByTest = true
            SocketCompat.shutdownReadWrite(viewers[index].sock)
            SocketCompat.closeSocket(viewers[index].sock)
        }
        Thread.sleep(forTimeInterval: 0.35 + Double(random.below(200)) / 1000)   // 暂停的观察者已经开始追帧
        let stopBegan = Date()
        server.stop()
        slowestStop = max(slowestStop, Date().timeIntervalSince(stopBegan))
        #if !os(Windows)
        if fault == .foreignClose, round == 0 {     // 「别人的」套接字这时才收尾，像前一个用例的异步关闭
            injectionsClosed = close(planted) == 0 && injectionsClosed
            planted = -1
        }
        #endif

        // 生产者此刻多半还在发：stop() 之后 set / publish 必须照常立刻返回
        if group.wait(timeout: .now() + 20) != .success {
            slowProducers += 1
            for viewer in viewers where !viewer.closedByTest { SocketCompat.shutdownReadWrite(viewer.sock) }
            _ = group.wait(timeout: .now() + 10)
        }
        for viewer in viewers where !viewer.closedByTest {
            let stats = viewer.probe.finish(quiet: 0.2, limit: 5)
            corruption += stats.corrupt
            deliveredFrames += stats.frames
        }
        if let paused = viewers.last, !paused.closedByTest { pausedViewerFrames += paused.probe.snapshot().frames }
        // 被拔掉的观察者只算拔之前收到的部分：它的流停在一半是测试造成的
        for viewer in viewers {
            orderErrors += viewer.tracker.errors
            forwardedFrames += viewer.tracker.count(ofStream: 0xB0)
        }
        if robotSock >= 0 { SocketCompat.closeSocket(robotSock) }
        for viewer in viewers where !viewer.closedByTest { SocketCompat.closeSocket(viewer.sock) }

        // stop() 之后：连接表清空、写线程全部退出、夹具的套接字全部放掉
        var problems: [String] = []
        if !nt4Wait(until: { server.connectionCount == 0 && server.writerThreadCountForTest == 0 }, limit: 5) {
            problems.append("连接 \(server.connectionCount)、写线程 \(server.writerThreadCountForTest)")
        }
        #if !os(Windows)
        if let problem = ledger.settle(limit: 5).problem { problems.append(problem) }
        if leaked >= 0 {     // 判定记完就清掉，不给后面的轮次和后面的用例留东西
            injectionsClosed = close(leaked) == 0 && injectionsClosed
            leaked = -1
        }
        #endif
        if !problems.isEmpty { uncleanRounds.append("第 \(round + 1) 轮：" + problems.joined(separator: "；")) }
    }

    check(uncleanRounds.isEmpty,
          "NT4 写压测：\(rounds) 轮 stop() 之后都是零连接、零写线程、零残留套接字（\(uncleanRounds.joined(separator: " | ")))")
    check(corruption == 0 && orderErrors == 0,
          "NT4 写压测：没被拔掉的观察者收到的 set / 转发帧流零错乱（错乱 \(corruption)，乱序 \(orderErrors)）")
    check(deliveredFrames > 0 && pausedViewerFrames > 0 && forwardedFrames > 0,
          "NT4 写压测：压测确实灌过了 set 与 forward 两条路径，暂停的观察者也收到了数据（送达 \(deliveredFrames) 帧，其中暂停的观察者 \(pausedViewerFrames) 帧、转发 \(forwardedFrames) 帧）")
    check(slowestSet.value < 0.05,
          "NT4 写压测：有观察者不读的时候 set() 也没被卡住（最慢一次 \(String(format: "%.3f", slowestSet.value))s）")
    check(slowestStop < 1.0, "NT4 写压测：流量进行中 stop() 也在 1 秒内返回（最慢 \(String(format: "%.3f", slowestStop))s）")
    check(slowProducers == 0, "NT4 写压测：stop() 之后生产者照常返回（卡住 \(slowProducers) 轮）")

    // 压测之后服务器照常起停；它的套接字也要在 stop() 之后放干净，再交给下一个用例
    #if !os(Windows)
    var survivorLedger = NT4FixtureSocketLedger()
    #endif
    let survivor = NT4Server(port: 0)
    survivor.publish(name: nt4BackpressureTopic, type: nt4BackpressureType)
    survivor.start(loopbackOnly: true)
    #if !os(Windows)
    survivorLedger.track(port: nt4ListeningEndpoint(survivor)?.port ?? 0)
    #endif
    if let client = nt4TestUpgradedClient(survivor, label: "NT4 写压测：压测之后的客户端") {
        nt4TestSendFrame(client.sock, payload: nt4BackpressureSubscribe)
        Thread.sleep(forTimeInterval: 0.1)
        survivor.set(name: nt4BackpressureTopic, .raw(Data([1])))
        var arrived = false
        for _ in 0..<4 {
            guard let frame = NT4Server.readTestFrame(client.sock), frame.opcode == 0x2 else { continue }
            arrived = true
            break
        }
        check(arrived, "NT4 写压测：压测之后新起的服务器照常下发值")
        SocketCompat.closeSocket(client.sock)
    } else {
        check(false, "NT4 写压测：压测之后新起的服务器接受客户端")
    }
    survivor.stop()
    #if !os(Windows)
    let leftover = survivorLedger.settle(limit: 3)
    check(leftover.isClean,
          "NT4 写压测：压测之后那台服务器 stop() 之后套接字全部放掉（\(leftover.problem ?? "干净")）")
    if fault != nil {
        // 按 close() 当时的返回值记，不按 fd 号事后回查：号早就分给别的套接字了
        check(injectionsClosed, "NT4 写压测（反向验证）：注入用的套接字都关掉了")
    }
    #endif
}

// MARK: 反向验证：写压测的「零残留套接字」判定不误报，也不漏报

#if !os(Windows)
/// 带注入开关在子进程里跑压测，返回 (退出码, 失败清单)
private func nt4RunWriterStressWithFault(_ fault: NT4WriterStressFault) -> (status: Int32, failures: [String]) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    var environment = ProcessInfo.processInfo.environment
    environment["MATCHSTICKS_DRIVER_STAION_TEST_ONLY"] = "nt4WriterStress"
    environment[nt4WriterStressFaultEnvironment] = fault.rawValue
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return (-1, ["子进程启动失败：\(error)"])
    }
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let failures = text.split(separator: "\n").filter { $0.hasPrefix("  ✗ ") }.map(String.init)
    return (process.terminationStatus, failures)
}

#endif

func nt4WriterLeakDetectionTests() {
    #if !os(Windows)
    // 基线里别人的套接字在压测期间正常关掉：不是泄漏，压测照常通过
    let foreign = nt4RunWriterStressWithFault(.foreignClose)
    check(foreign.status == 0 && foreign.failures.isEmpty,
          "NT4 写压测判定：基线里别人的套接字在压测期间关掉，不算泄漏（退出码 \(foreign.status)\(foreign.failures.isEmpty ? "" : "：" + foreign.failures.joined(separator: " | "))）")
    // 服务器接入的套接字真泄漏，编号还顶着基线里的号：必须报出来，而且只报这一处
    let leaked = nt4RunWriterStressWithFault(.leakedAccepted)
    check(leaked.status == 1 && leaked.failures.count == 1 && leaked.failures[0].contains("零残留套接字")
          && leaked.failures[0].contains("夹具端口上还挂着 1 个套接字"),
          "NT4 写压测判定：服务器接入的套接字泄漏、编号顶着基线里的号，照样报出来（退出码 \(leaked.status)：\(leaked.failures.joined(separator: " | "))）")
    #endif
}

// MARK: SocketCompat.setSendTimeout

func nt4SendTimeoutWrapperTests() {
    // 回环 TCP 一对：接收方不读，发送方把缓冲写满
    let listener = SocketCompat.tcpSocket()
    guard listener >= 0 else { check(false, "发送超时封装：创建监听套接字"); return }
    defer { SocketCompat.closeSocket(listener) }
    SocketCompat.setReuseAddress(listener)
    var address = SocketCompat.loopbackAddress(port: 0)
    guard SocketCompat.bindSocket(listener, &address) == 0, SocketCompat.listenSocket(listener, backlog: 1) == 0,
          let local = SocketCompat.localAddress(listener) else {
        check(false, "发送超时封装：绑定回环临时端口")
        return
    }
    let writer = nt4TestConnect("127.0.0.1", port: SocketCompat.port(of: local))
    guard writer >= 0 else { check(false, "发送超时封装：连接监听套接字"); return }
    defer { SocketCompat.closeSocket(writer) }
    let reader = SocketCompat.acceptSocket(listener)
    guard reader >= 0 else { check(false, "发送超时封装：accept"); return }
    defer { SocketCompat.closeSocket(reader) }   // 接收方全程不读

    check(SocketCompat.setSendTimeout(writer, seconds: 0, microseconds: 200_000), "发送超时 0.2 秒设置成功")
    check(SocketCompat.sendAll(writer, Data([1, 2, 3])), "设了发送超时之后，缓冲有空间时照常写得出去")

    // 一直写到一个 64 KiB 的块写不出去为止，最多 64 MiB（1024 块）：远大于任何平台的回环缓冲。
    // blockedFor 只量「最后一次写得动」到「写失败」之间这一段，也就是 send 真正等住的时间
    let chunk = Data(repeating: 0, count: 1 << 16)
    var failure: Int32?
    var blockedFor: TimeInterval = 0
    var lastProgress = Date()
    for _ in 0..<1024 {
        if SocketCompat.sendData(writer, chunk) > 0 {
            lastProgress = Date()
            continue
        }
        failure = SocketCompat.lastError
        blockedFor = Date().timeIntervalSince(lastProgress)
        break
    }
    check(failure.map { SocketCompat.wouldBlock($0) } == true,
          "发送超时到期报的是 EAGAIN/EWOULDBLOCK 一类（Windows 为 WSAETIMEDOUT）：得到 \(failure.map(String.init) ?? "64 MiB 全都写得进去，没有失败")")
    check(failure != nil && blockedFor >= 0.15 && blockedFor < 5,
          "写不动之后 send 在 0.2 秒左右到期（等了 \(String(format: "%.2f", blockedFor))s）")
    // 发送缓冲会自调变大：刚超时之后紧接着的那一发可能又写得进去（Linux 上实测如此）。
    // 多发几次直到它确实写不出，再核对带回来的错误码
    var reported: Int32?
    let retryDeadline = Date().addingTimeInterval(8)
    while reported == nil && Date() < retryDeadline {
        reported = SocketCompat.sendAllReportingError(writer, chunk)
    }
    check(reported == failure,
          "sendAllReportingError 写不出时带回同一个错误码（得到 \(reported.map(String.init) ?? "8 秒内一直写得出去")）")
}
