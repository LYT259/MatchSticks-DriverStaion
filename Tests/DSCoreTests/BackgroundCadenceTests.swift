import Foundation
import DSCore

// MARK: #400 后台控制环节拍、逐包发送时序探针与热路径去开销回归测试（三平台可跑）

private final class PacketTimingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var samplesValue: [DSClient.PacketTiming] = []

    func record(_ timing: DSClient.PacketTiming) {
        lock.lock()
        samplesValue.append(timing)
        lock.unlock()
    }

    var samples: [DSClient.PacketTiming] {
        lock.lock(); defer { lock.unlock() }
        return samplesValue
    }
}

private final class TCPFrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var listenSock: Int32 = -1
    private var clientSock: Int32 = -1
    private var stopFlag = false
    private var descriptorPayloadsValue: [Data] = []
    private(set) var port: UInt16 = 0

    func start() -> Bool {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return false }
        _ = SocketCompat.setReuseAddress(fd)
        guard var addr = SocketCompat.address("127.0.0.1", port: 0),
              SocketCompat.bindSocket(fd, &addr) == 0,
              SocketCompat.listenSocket(fd, backlog: 2) == 0,
              let localAddr = SocketCompat.localAddress(fd) else {
            SocketCompat.closeSocket(fd)
            return false
        }
        let boundPort = SocketCompat.port(of: localAddr)
        guard boundPort > 0 else {
            SocketCompat.closeSocket(fd)
            return false
        }
        listenSock = fd
        port = boundPort
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
        return true
    }

    private func acceptLoop() {
        let accepted = SocketCompat.acceptSocket(listenSock)
        guard accepted >= 0 else { return }
        lock.lock()
        if stopFlag {
            lock.unlock()
            SocketCompat.closeSocket(accepted)
            return
        }
        clientSock = accepted
        lock.unlock()
        _ = SocketCompat.setNonBlocking(accepted)

        var buf = [UInt8](repeating: 0, count: 4096)
        var pending = Data()
        while true {
            lock.lock(); let done = stopFlag; lock.unlock()
            if done { break }
            let n = SocketCompat.receive(accepted, &buf, buf.count)
            if n > 0 {
                pending.append(contentsOf: buf[0..<n])
                let (frames, remainder) = NICodec.extractTCPFrames(from: pending)
                pending = remainder
                let descs = frames.filter { $0.id == 0x02 }.map(\.payload)
                if !descs.isEmpty {
                    lock.lock()
                    descriptorPayloadsValue.append(contentsOf: descs)
                    lock.unlock()
                }
            } else if n == 0 {
                break
            } else if SocketCompat.wouldBlock(SocketCompat.lastError) {
                Thread.sleep(forTimeInterval: 0.01)
            } else {
                break
            }
        }
    }

    var descriptorPayloads: [Data] {
        lock.lock(); defer { lock.unlock() }
        return descriptorPayloadsValue
    }

    func stop() {
        lock.lock()
        stopFlag = true
        let l = listenSock; listenSock = -1
        let c = clientSock; clientSock = -1
        lock.unlock()
        if c >= 0 { SocketCompat.shutdownReadWrite(c); SocketCompat.closeSocket(c) }
        if l >= 0 { SocketCompat.shutdownReadWrite(l); SocketCompat.closeSocket(l) }
    }
}

private final class DescriptorSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptorsValue: [NICodec.JoystickDescriptor]

    init(_ initial: [NICodec.JoystickDescriptor]) {
        descriptorsValue = initial
    }

    var descriptors: [NICodec.JoystickDescriptor] {
        get { lock.lock(); defer { lock.unlock() }; return descriptorsValue }
        set { lock.lock(); descriptorsValue = newValue; lock.unlock() }
    }
}

func dsClientPacketTimingObserverTests() {
    let server = ScenarioServer(controlPort: 12_480)
    guard server.start() else {
        check(false, "packetTimingObserver：隔离控制口 12480 启动失败")
        return
    }
    defer { server.stop() }

    let recorder = PacketTimingRecorder()
    let client = DSClient()
    client.snapshotProvider = { DSClient.Snapshot() }
    client.heartbeatAge = { 0.004 }
    client.packetTimingObserver = { recorder.record($0) }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = 12_480
        $0.responsePort = 12_481
        $0.tcpPort = 12_482
    }
    client.start()
    defer { client.stop() }

    check(bindFailureWait(2.0) { recorder.samples.count >= 12 },
          "packetTimingObserver：收到至少 12 个控制包发送样本（实得 \(recorder.samples.count)）")

    let samples = recorder.samples
    check(!samples.isEmpty, "packetTimingObserver：非空样本集")
    let orderingValid = samples.allSatisfy { s in
        s.tickStart > 0 &&
        s.tickStart <= s.beforeSend &&
        s.beforeSend <= s.afterSend &&
        s.afterSend <= s.tickEnd &&
        s.snapshotWaitMs >= 0 &&
        s.bindMs >= 0 &&
        abs(s.heartbeatAgeMs - 4.0) < 0.001
    }
    check(orderingValid, "packetTimingObserver：单调时刻顺序 tickStart <= beforeSend <= afterSend <= tickEnd 与各分量合法")

    var monotonicSeq = true
    for pair in zip(samples, samples.dropFirst()) {
        if pair.1.seq != pair.0.seq &+ 1 { monotonicSeq = false; break }
        if pair.1.beforeSend < pair.0.beforeSend { monotonicSeq = false; break }
    }
    check(monotonicSeq, "packetTimingObserver：序号严格逐包递增且发送时刻单调")

    client.packetTimingObserver = nil
    Thread.sleep(forTimeInterval: 0.06)
    let countAfterClear = recorder.samples.count
    Thread.sleep(forTimeInterval: 0.12)
    check(recorder.samples.count == countAfterClear, "packetTimingObserver：置 nil 后立即停止回调")
}

func dsClientTCPDescriptorDedupTests() {
    let server = ScenarioServer(controlPort: 12_484)
    guard server.start() else {
        check(false, "TCP 描述符去重：隔离控制口 12484 启动失败")
        return
    }
    defer { server.stop() }

    let tcp = TCPFrameCollector()
    guard tcp.start() else {
        check(false, "TCP 描述符去重：临时 TCP 监听启动失败")
        return
    }
    defer { tcp.stop() }

    var first = NICodec.JoystickDescriptor()
    first.index = 0; first.isXbox = true; first.type = 1; first.name = "Pad A"
    first.axisTypes = [0, 1]; first.buttonCount = 10; first.povCount = 1
    var second = NICodec.JoystickDescriptor()
    second.index = 0; second.isXbox = true; second.type = 1; second.name = "Pad B"
    second.axisTypes = [0, 1, 2]; second.buttonCount = 12; second.povCount = 1
    let box = DescriptorSnapshotBox([first])

    let client = DSClient()
    client.snapshotProvider = {
        var snap = DSClient.Snapshot()
        snap.joystickDescriptors = box.descriptors
        return snap
    }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = 12_484
        $0.responsePort = 12_485
        $0.tcpPort = tcp.port
    }
    client.start()
    defer { client.stop() }

    check(bindFailureWait(3.0) { tcp.descriptorPayloads.count == 1 },
          "TCP 描述符去重：首次建链只发 1 帧（实得 \(tcp.descriptorPayloads.count)）")
    Thread.sleep(forTimeInterval: 0.25)
    check(tcp.descriptorPayloads.count == 1,
          "TCP 描述符去重：连续多拍内容不变绝不重复发送（实得 \(tcp.descriptorPayloads.count)）")

    box.descriptors = [second]
    check(bindFailureWait(1.5) { tcp.descriptorPayloads.count == 2 },
          "TCP 描述符去重：描述符变化后发送新帧（实得 \(tcp.descriptorPayloads.count)）")
    Thread.sleep(forTimeInterval: 0.15)
    check(tcp.descriptorPayloads.count == 2,
          "TCP 描述符去重：新描述符稳定后不再重复发送（实得 \(tcp.descriptorPayloads.count)）")

    box.descriptors = []
    check(bindFailureWait(1.5) { tcp.descriptorPayloads.count == 3 },
          "TCP 描述符去重：清空回空列表时发送清空帧（实得 \(tcp.descriptorPayloads.count)）")
    check(tcp.descriptorPayloads.last?.isEmpty == true,
          "TCP 描述符去重：清空帧载荷为空")
}

func directInterfaceLinkIndexConsistencyTests() {
    let candidates = DirectInterface.ipv4Candidates()
    #if !os(Windows)
    check(!candidates.isEmpty, "DirectInterface：本机至少枚举出一个 IPv4 接口（含回环）")
    for candidate in candidates {
        let expected = SocketCompat.interfaceIndex(named: candidate.name)
        check(candidate.index > 0 && candidate.index == expected,
              "DirectInterface：\(candidate.name) 索引 \(candidate.index) 必须与 if_nametoindex(\(expected)) 逐项一致")
    }
    #else
    // Windows 上未走 getifaddrs AF_LINK；保持编译通过与基础非崩验证
    _ = candidates
    check(true, "DirectInterface：Windows 路径无 AF_LINK 变更")
    #endif
}

func byteWriterAndWPILogTimestampTests() {
    var w = ByteWriter()
    w.bytes(Data([0xDE, 0xAD]))
    w.bytes([UInt8]([0xBE, 0xEF]))
    check(Array(w.data) == [0xDE, 0xAD, 0xBE, 0xEF], "ByteWriter.bytes Data 与序列重载逐字节一致")

    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-wpilog-ts-\(UUID().uuidString).wpilog")
    defer { try? FileManager.default.removeItem(at: tmp) }
    do {
        let writer = try WPILogWriter(fileURL: tmp)
        let dID = writer.startEntry(name: "/test/d", type: "double")
        let bID = writer.startEntry(name: "/test/b", type: "boolean")
        let sID = writer.startEntry(name: "/test/s", type: "string")
        let iID = writer.startEntry(name: "/test/i", type: "int64")
        writer.appendDouble(dID, 12.5, timestampUs: 1_111_000)
        writer.appendBoolean(bID, true, timestampUs: 2_222_000)
        writer.appendString(sID, "Teleop", timestampUs: 3_333_000)
        writer.appendInt64(iID, -42, timestampUs: 4_444_000)
        writer.close()

        let file = try WPILogFile(fileURL: tmp)
        let byEntry = Dictionary(grouping: file.records, by: \.entry)
        check(byEntry[dID]?.first?.timestampUs == 1_111_000, "WPILogWriter double 保留显式 timestampUs")
        check(byEntry[bID]?.first?.timestampUs == 2_222_000, "WPILogWriter boolean 保留显式 timestampUs")
        check(byEntry[sID]?.first?.timestampUs == 3_333_000, "WPILogWriter string 保留显式 timestampUs")
        check(byEntry[iID]?.first?.timestampUs == 4_444_000, "WPILogWriter int64 保留显式 timestampUs")
    } catch {
        check(false, "WPILogWriter 显式时间戳测试失败：\(error)")
    }
}
