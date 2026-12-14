// DSCoreRoomBench — 成员链路的可控中继（测试夹具，不是被测对象）。
//
// 回环上没法按进程掐断一条 TCP：tcpdrop 要 root，套接字又在被测进程手里。所以让被测成员经一条用户态
// 转发中继连到房主，断链动作落在中继上：
//   • forward    —— 正常双向转发；
//   • blackhole  —— 两端套接字都留着，数据收到即丢：相当于拔了网线，链路「通着」却哑了，只能靠心跳超时发现；
//   • cut        —— 关掉监听并关闭已有连接：成员当场读到 EOF，相当于对端确定断开。
import Foundation
import DSCore

final class LinkRelay: @unchecked Sendable {
    enum Mode: String { case forward, blackhole, cut }

    private let lock = NSLock()
    private var mode: Mode = .forward
    private var listenFD: Int32 = -1
    private var stopped = false
    private var pairs: [Pair] = []
    private let listenPort: UInt16
    private let upstreamPort: UInt16
    private let log: JSONLWriter

    /// 一对已接通的连接：成员侧与房主侧各一个套接字，两条泵线程各管一个方向。
    private final class Pair: @unchecked Sendable {
        let client: Int32
        let upstream: Int32
        let lock = NSLock()
        var open = true
        var livePumps = 2
        var clientToHost = 0
        var hostToClient = 0

        init(client: Int32, upstream: Int32) {
            self.client = client
            self.upstream = upstream
        }
    }

    init(listenPort: UInt16, upstreamPort: UInt16, log: JSONLWriter) {
        self.listenPort = listenPort
        self.upstreamPort = upstreamPort
        self.log = log
    }

    private var currentMode: Mode { lock.lock(); defer { lock.unlock() }; return mode }
    /// 还没关干净 descriptor 的连接对数（收尾复核用）。
    var pairCount: Int { lock.lock(); defer { lock.unlock() }; return pairs.count }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func note(_ event: String, _ extra: [String: Any] = [:]) {
        var line = extra
        line["t"] = NSNumber(value: benchNowNS())
        line["event"] = event
        log.write(line)
    }

    /// 开始监听成员侧入口。
    func start() throws {
        try openListener()
        note("started", ["listenPort": NSNumber(value: listenPort), "upstreamPort": NSNumber(value: upstreamPort)])
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    private func openListener() throws {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { throw BenchProcessError.failed("中继：建套接字失败") }
        _ = SocketCompat.setReuseAddress(fd)
        var address = SocketCompat.loopbackAddress(port: listenPort)
        guard SocketCompat.bindSocket(fd, &address) == 0 else {
            SocketCompat.closeSocket(fd)
            throw BenchProcessError.failed("中继：绑 127.0.0.1:\(listenPort) 失败")
        }
        guard SocketCompat.setNonBlocking(fd), SocketCompat.listenSocket(fd, backlog: 8) == 0 else {
            SocketCompat.closeSocket(fd)
            throw BenchProcessError.failed("中继：监听 127.0.0.1:\(listenPort) 失败")
        }
        lock.lock()
        listenFD = fd
        lock.unlock()
    }

    private func closeListener() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 { SocketCompat.closeSocket(fd) }
    }

    private func acceptLoop() {
        while !isStopped {
            lock.lock()
            let fd = listenFD
            let accepting = mode != .cut
            lock.unlock()
            guard fd >= 0 else { Thread.sleep(forTimeInterval: 0.02); continue }
            if !accepting { Thread.sleep(forTimeInterval: 0.02); continue }
            guard SocketCompat.waitReadable(fd, timeoutMs: 100) else { continue }
            lock.lock()
            let stillCut = mode == .cut
            lock.unlock()
            if stillCut { continue }
            let accepted = SocketCompat.acceptSocket(fd)
            guard accepted >= 0 else { continue }
            admit(accepted)
        }
    }

    private func admit(_ client: Int32) {
        _ = SocketCompat.setNonBlocking(client)
        let upstream = SocketCompat.tcpSocket()
        guard upstream >= 0 else {
            SocketCompat.closeSocket(client)
            return
        }
        _ = SocketCompat.setReuseAddress(upstream)
        var address = SocketCompat.loopbackAddress(port: upstreamPort)
        guard SocketCompat.connectSocket(upstream, &address) == 0 else {
            note("upstreamRefused", ["errno": NSNumber(value: SocketCompat.lastError)])
            SocketCompat.closeSocket(upstream)
            SocketCompat.closeSocket(client)
            return
        }
        _ = SocketCompat.setNonBlocking(upstream)
        let pair = Pair(client: client, upstream: upstream)
        lock.lock()
        if mode == .cut {
            // 这一对还没有泵线程在跑（线程在入名单之后才起），可以直接关描述符
            lock.unlock()
            SocketCompat.closeSocket(upstream)
            SocketCompat.closeSocket(client)
            note("pairClosed", ["why": "cutWhileAdmitting", "memberToHostBytes": 0, "hostToMemberBytes": 0])
            return
        }
        pairs.append(pair)
        lock.unlock()
        note("connected")
        Thread.detachNewThread { [weak self, weak pair] in
            guard let self, let pair else { return }
            self.pump(pair, from: pair.client, to: pair.upstream, direction: "memberToHost")
        }
        Thread.detachNewThread { [weak self, weak pair] in
            guard let self, let pair else { return }
            self.pump(pair, from: pair.upstream, to: pair.client, direction: "hostToMember")
        }
    }

    private func pump(_ pair: Pair, from source: Int32, to sink: Int32, direction: String) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = SocketCompat.receiveWithin(source, &buffer, buffer.count, timeoutMs: 20)
            if count == 0 {
                finish(pair, why: "eof_" + direction)
                return
            }
            if count < 0 {
                if count == -2 {
                    finish(pair, why: "error_" + direction)
                    return
                }
                if currentMode == .cut {
                    finish(pair, why: "cut")
                    return
                }
                continue
            }
            if currentMode != .forward {
                // 吞掉这一段；时间只记第一次丢包。
                pair.lock.lock()
                let first = pair.clientToHost == 0 && pair.hostToClient == 0
                pair.lock.unlock()
                if first { note("dropping", ["direction": direction, "bytes": NSNumber(value: count)]) }
                continue
            }
            let data = Data(buffer[0..<count])
            guard SocketCompat.sendWithin(sink, data, timeoutMs: 1000) else {
                finish(pair, why: "sendFailed_" + direction)
                return
            }
            pair.lock.lock()
            if direction == "memberToHost" { pair.clientToHost += count } else { pair.hostToClient += count }
            pair.lock.unlock()
        }
    }

    /// 一条泵线程退出。第一个退出的先 shutdown 叫醒另一条；最后一个退出的再关两个描述符
    ///（避免描述符号被复用时另一条线程还在读），并把它从在用名单里摘掉。
    private func finish(_ pair: Pair, why: String) {
        pair.lock.lock()
        let first = pair.livePumps == 2
        pair.livePumps -= 1
        let last = pair.livePumps == 0
        let toHost = pair.clientToHost
        let toMember = pair.hostToClient
        pair.lock.unlock()
        if first {
            SocketCompat.shutdownReadWrite(pair.client)
            SocketCompat.shutdownReadWrite(pair.upstream)
            note("pairClosed", ["why": why, "memberToHostBytes": NSNumber(value: toHost), "hostToMemberBytes": NSNumber(value: toMember)])
        }
        if last {
            SocketCompat.closeSocket(pair.client)
            SocketCompat.closeSocket(pair.upstream)
            lock.lock()
            pairs.removeAll { $0 === pair }
            lock.unlock()
        }
    }

    /// 外部要求断开一对连接（切到 cut、停中继）：只 shutdown 叫醒两条泵线程并记一笔。
    /// 描述符不在这里关——两条泵线程各自退出时会走 finish，由最后那个关。
    private func requestClose(_ pair: Pair, why: String) {
        pair.lock.lock()
        let wasOpen = pair.open
        pair.open = false
        let toHost = pair.clientToHost
        let toMember = pair.hostToClient
        pair.lock.unlock()
        guard wasOpen else { return }
        SocketCompat.shutdownReadWrite(pair.client)
        SocketCompat.shutdownReadWrite(pair.upstream)
        note("pairClosed", ["why": why, "memberToHostBytes": NSNumber(value: toHost), "hostToMemberBytes": NSNumber(value: toMember)])
    }

    /// 切换模式。cut 会关监听并断开全部已有连接；从 cut 回到别的模式会重新监听同一个端口。
    func setMode(_ newMode: Mode) throws {
        let previous = currentMode
        guard previous != newMode else { return }
        note("mode", ["from": previous.rawValue, "to": newMode.rawValue])
        lock.lock()
        mode = newMode
        let active = pairs
        lock.unlock()
        if newMode == .cut {
            closeListener()
            for pair in active { requestClose(pair, why: "cut") }
        } else if previous == .cut {
            try openListener()
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        let active = pairs
        lock.unlock()
        closeListener()
        for pair in active { requestClose(pair, why: "stopped") }
        // 等泵线程把描述符关掉：它们靠 shutdown 叫醒，最多再等一个读取周期
        let deadline = benchNowNS() &+ 2_000_000_000
        while benchNowNS() < deadline {
            lock.lock()
            let remaining = pairs.count
            lock.unlock()
            if remaining == 0 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}
