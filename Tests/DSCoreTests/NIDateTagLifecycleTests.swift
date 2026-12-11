import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif
import DSCore

private final class DateTagResponder: @unchecked Sendable {
    private let lock = NSLock()
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var stopped = false
    private var repliesEnabled = true
    private(set) var port: UInt16 = 0

    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        txSock = SocketCompat.udpSocket()
        guard rxSock >= 0, txSock >= 0 else {
            closeSockets()
            return false
        }
        _ = SocketCompat.setNonBlocking(rxSock)
        var address = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(rxSock, &address) == 0,
              let local = SocketCompat.localAddress(rxSock) else {
            closeSockets()
            return false
        }
        port = SocketCompat.port(of: local)
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    func setRepliesEnabled(_ enabled: Bool) {
        lock.lock()
        repliesEnabled = enabled
        lock.unlock()
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        closeSockets()
    }

    private func closeSockets() {
        if rxSock >= 0 {
            SocketCompat.shutdownReadWrite(rxSock)
            SocketCompat.closeSocket(rxSock)
            rxSock = -1
        }
        if txSock >= 0 {
            SocketCompat.closeSocket(txSock)
            txSock = -1
        }
    }

    private func loop() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var seq: UInt16 = 0
        while true {
            lock.lock()
            let shouldStop = stopped
            let shouldReply = repliesEnabled
            lock.unlock()
            if shouldStop { break }

            var source = SocketCompat.emptyAddress()
            let received = SocketCompat.receiveFrom(rxSock, &buffer, buffer.count, &source)
            if received <= 0 {
                Thread.sleep(forTimeInterval: 0.005)
                continue
            }
            guard shouldReply, NICodec.decodeControl(Data(buffer[0..<received])) != nil else { continue }
            seq &+= 1
            sendResponse(seq: seq, to: source)
        }
    }

    private func sendResponse(seq: UInt16, to source: sockaddr_in) {
        var writer = ByteWriter()
        writer.u16be(seq)
        writer.u8(NICodec.commVersion)
        var status = RobotStatus()
        status.enabled = false
        writer.u8(status.raw)
        var trace = RobotTrace()
        trace.isRoboRIO = true
        trace.disabled = true
        writer.u8(trace.raw)
        writer.u16be(0x0C40)
        writer.u8(1)
        var destination = source
        _ = SocketCompat.sendDatagram(txSock, writer.data, &destination)
    }
}

private final class DateTagCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var controls: [NICodec.ControlPacket] = []

    func record(direction: RecordedDirection, data: Data) {
        guard direction == .controlOut, let packet = NICodec.decodeControl(data) else { return }
        lock.lock()
        controls.append(packet)
        lock.unlock()
    }

    var taggedPackets: [NICodec.ControlPacket] {
        lock.lock()
        defer { lock.unlock() }
        return controls.filter { $0.date != nil || $0.timeZone != nil }
    }
}

private final class DateTagEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [DSClient.CommState] = []

    func record(_ event: DSClient.Event) {
        guard case .commState(let state) = event else { return }
        lock.lock()
        states.append(state)
        lock.unlock()
    }

    var searchingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return states.filter { $0 == .searching }.count
    }
}

private func dateTagWait(_ timeout: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    } while Date() < deadline
    return condition()
}

func dateTagLifecycleTests() {
    let first = DateTagResponder()
    guard first.start() else {
        check(false, "日期标签：首应答器绑定临时端口")
        return
    }
    defer { first.stop() }

    let capture = DateTagCapture()
    let events = DateTagEvents()
    let client = DSClient()
    client.recordSink = { direction, data in capture.record(direction: direction, data: data) }
    client.eventHandler = { events.record($0) }
    client.dateProvider = { Date(timeIntervalSince1970: 0) }
    client.timeZoneProvider = { "UTC" }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = first.port
        $0.responsePort = 0
        $0.tcpPort = 0
        $0.silenceLimit = 0.2
    }
    client.start()
    defer { client.stop() }

    check(dateTagWait(4.0) { !capture.taggedPackets.isEmpty },
          "requestDate=1 首包建链后实际发出日期与时区标签")
    let initialTagged = capture.taggedPackets
    check(initialTagged.allSatisfy { $0.date != nil && $0.timeZone == "UTC" },
          "首轮每个日期标签控制包同时带 0x0F 与 0x10，时区为 UTC")

    Thread.sleep(forTimeInterval: 0.3)
    let initialCount = capture.taggedPackets.count
    check(initialCount == 1,
          "requestDate 持续为 1 也不逐帧重发（实际 \(initialCount) 轮）")

    let searchingBeforeSilence = events.searchingCount
    first.setRepliesEnabled(false)
    check(dateTagWait(4.0) { events.searchingCount > searchingBeforeSilence },
          "停止应答后进入 searching，形成真实断链边界")
    first.setRepliesEnabled(true)
    check(dateTagWait(4.0) { capture.taggedPackets.count >= initialCount + 1 },
          "恢复应答并重连后再次发出日期与时区标签")
    Thread.sleep(forTimeInterval: 0.2)
    let reconnectedCount = capture.taggedPackets.count
    check(reconnectedCount == initialCount + 1,
          "重连后仍只新增一轮（实际 \(reconnectedCount) 轮）")

    let second = DateTagResponder()
    guard second.start() else {
        check(false, "日期标签：第二应答器绑定临时端口")
        return
    }
    defer { second.stop() }
    client.updateConfig { $0.controlPort = second.port }
    check(dateTagWait(4.0) { capture.taggedPackets.count >= reconnectedCount + 1 },
          "切换目标后新连接再次发出日期与时区标签")
    Thread.sleep(forTimeInterval: 0.2)
    check(capture.taggedPackets.count == reconnectedCount + 1,
          "切目标后也只新增一轮（实际 \(capture.taggedPackets.count) 轮）")
    check(capture.taggedPackets.allSatisfy { $0.date != nil && $0.timeZone == "UTC" },
          "所有连接轮次的实际线上控制包都同时包含完整日期与时区")
}
