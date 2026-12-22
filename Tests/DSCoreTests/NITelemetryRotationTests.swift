import Foundation
import DSCore
import DSCoreFFI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif

private func niTelemetryHex(_ text: String) -> Data {
    var result = Data()
    var index = text.startIndex
    while index < text.endIndex {
        let end = text.index(index, offsetBy: 2)
        guard let byte = UInt8(String(text[index..<end]), radix: 16) else {
            preconditionFailure("invalid telemetry hex")
        }
        result.append(byte)
        index = end
    }
    return result
}

private func niTelemetryData(seq: UInt16 = 1, tags: [(UInt8, Data)] = []) -> Data {
    var writer = ByteWriter()
    writer.u16be(seq)
    writer.u8(NICodec.commVersion)
    writer.u8(0)
    writer.u8(0x31)
    writer.u16be(0x0C40)
    writer.u8(0)
    for (id, payload) in tags {
        NICodec.appendTag(id, payload, to: &writer)
    }
    return writer.data
}

private func niTelemetryPacket(seq: UInt16 = 1, tags: [(UInt8, Data)] = []) -> NICodec.ResponsePacket {
    guard let packet = NICodec.decodeResponse(niTelemetryData(seq: seq, tags: tags)) else {
        preconditionFailure("telemetry fixture did not decode")
    }
    return packet
}

private func rio1TelemetryCores() -> [[Float]] {
    [
        [Float(bitPattern: 0x417E6DD4), 0, 0, Float(bitPattern: 0x40974A6E)],
        [Float(bitPattern: 0x41750020), 0, 0, Float(bitPattern: 0x407893B3)],
    ]
}

private func rio2TelemetryCores() -> [[Float]] {
    [
        [Float(bitPattern: 0x42AFD6B7), 0, 0, Float(bitPattern: 0x40F864DE)],
        [Float(bitPattern: 0x42872909), 0, 0, Float(bitPattern: 0x40E889C5)],
    ]
}

private let rio1CPUPayload = "02417e6dd4000000000000000040974a6e417500200000000000000000407893b3"
private let rio2CPUPayload = "0242afd6b7000000000000000040f864de42872909000000000000000040e889c5"

private func niRealTelemetrySampleTests() {
    let samples = [
        ("roboRIO 1.0", "000000000f972000", UInt32(0x0F97_2000)),
        ("roboRIO 2.0", "0000000002758000", UInt32(0x0275_8000)),
    ]
    for (name, payload, expectedFree) in samples {
        let packet = niTelemetryPacket(tags: [(0x06, niTelemetryHex(payload))])
        check(packet.presentTags.contains(0x06), "\(name)：0x06 存在于 presentTags")
        check(packet.ramBlock == 0, "\(name)：RAM 前四字节是 Block=0")
        check(packet.ramFreeBytes == expectedFree,
              "\(name)：RAM 后四字节是 Free Space（得到 \(packet.ramFreeBytes)）")
        check(packet.ramUsedBytes == packet.ramBlock && packet.ramTotalBytes == packet.ramFreeBytes,
              "\(name)：旧 RAM 字段保持原始双字段兼容映射")
    }

    let cpuSamples = [
        ("roboRIO 1.0", rio1CPUPayload, rio1TelemetryCores()),
        ("roboRIO 2.0", rio2CPUPayload, rio2TelemetryCores()),
    ]
    for (name, payload, expected) in cpuSamples {
        let packet = niTelemetryPacket(tags: [(0x05, niTelemetryHex(payload))])
        check(packet.presentTags.contains(0x05), "\(name)：0x05 存在于 presentTags")
        check(packet.cpu.cores == expected, "\(name)：CPU 实物浮点逐位保持")
        check(packet.cpu.cores.flatMap { $0 }.allSatisfy { (0...100).contains($0) },
              "\(name)：CPU 原始值使用 0...100 百分比刻度，不在解码层重复缩放")
    }
}

private struct NITelemetryBridgeStatus: Decodable {
    var ramBlock: UInt32?
    var ramFreeBytes: UInt32?
    var ramUsedBytes: UInt32?
    var ramTotalBytes: UInt32?
    var diskFreeBytes: UInt32?
    var cpuCores: [[Float]]
    var canUtilizationPercent: Float?
    var canBusOffCount: UInt32?
    var canTxFullCount: UInt32?
}

private func niBridgeStatus(_ bridge: CoreBridge) -> NITelemetryBridgeStatus {
    guard let data = bridge.pollJSON().data(using: .utf8),
          let status = try? JSONDecoder().decode(NITelemetryBridgeStatus.self, from: data) else {
        preconditionFailure("CoreBridge telemetry JSON did not decode")
    }
    return status
}

private func niCheckBridgePopulated(_ status: NITelemetryBridgeStatus, _ context: String) {
    check(status.ramBlock == 0 && status.ramFreeBytes == 0x0275_8000,
          "\(context)：规范 RAM 字段保留")
    check(status.ramUsedBytes == 0 && status.ramTotalBytes == 0x0275_8000,
          "\(context)：兼容 RAM 字段保留")
    check(status.diskFreeBytes == 42, "\(context)：Disk 保留")
    check(status.cpuCores == rio2TelemetryCores(), "\(context)：CPU 保留")
    check(status.canUtilizationPercent.map { abs($0 - Float(bitPattern: 0x3E98AF70)) < 0.000001 } == true
          && status.canBusOffCount == 0 && status.canTxFullCount == 6,
          "\(context)：CAN 保留")
}

private func niCheckBridgeCleared(_ status: NITelemetryBridgeStatus, _ context: String) {
    check(status.ramBlock == nil && status.ramFreeBytes == nil
          && status.ramUsedBytes == nil && status.ramTotalBytes == nil,
          "\(context)：RAM 新旧字段清空")
    check(status.diskFreeBytes == nil, "\(context)：Disk 清空")
    check(status.cpuCores.isEmpty, "\(context)：CPU 清空")
    check(status.canUtilizationPercent == nil && status.canBusOffCount == nil && status.canTxFullCount == nil,
          "\(context)：CAN 清空")
}

private func niCoreBridgeRotationTests() {
    let bridge = CoreBridge(client: DSClient())
    let full = niTelemetryPacket(tags: [
        (0x06, niTelemetryHex("0000000002758000")),
        (0x04, niTelemetryHex("0000002a")),
        (0x05, niTelemetryHex(rio2CPUPayload)),
        (0x0E, niTelemetryHex("3e98af7000000000000000060000")),
    ])
    let bare = niTelemetryPacket(seq: 2)

    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.2")))
    bridge.handleClientEvent(.response(full))
    niCheckBridgePopulated(niBridgeStatus(bridge), "完整标签")
    bridge.handleClientEvent(.response(bare))
    niCheckBridgePopulated(niBridgeStatus(bridge), "紧随裸头")

    bridge.handleClientEvent(.commState(.searching))
    niCheckBridgeCleared(niBridgeStatus(bridge), "searching 断链")

    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.2")))
    bridge.handleClientEvent(.response(full))
    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.3")))
    niCheckBridgeCleared(niBridgeStatus(bridge), "connected host 切换")

    bridge.handleClientEvent(.response(full))
    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.3")))
    niCheckBridgePopulated(niBridgeStatus(bridge), "同 host 重复 connected")

    // 0x0E 利用率桥接保持 0–1 原始比例；非有限值转 nil，不破坏 pollJSON 编码，也不丢计数器。
    for ratio in [Float(0), 0.5, 1.0] {
        var payload = ByteWriter()
        payload.f32be(ratio); payload.u32be(7); payload.u32be(9); payload.u8(1); payload.u8(2)
        bridge.handleClientEvent(.response(niTelemetryPacket(seq: 10, tags: [(0x0E, payload.data)])))
        let s = niBridgeStatus(bridge)
        check(s.canUtilizationPercent.map { abs($0 - ratio) < 0.000001 } == true
              && s.canBusOffCount == 7 && s.canTxFullCount == 9,
              "CoreBridge 0x0E 原始比例透传：\(ratio)")
    }
    for invalid in [Float.nan, .infinity, -.infinity] {
        var payload = ByteWriter()
        payload.f32be(invalid); payload.u32be(4); payload.u32be(5); payload.u8(0); payload.u8(0)
        bridge.handleClientEvent(.response(niTelemetryPacket(seq: 11, tags: [(0x0E, payload.data)])))
        let s = niBridgeStatus(bridge)
        check(s.canUtilizationPercent == nil && s.canBusOffCount == 4 && s.canTxFullCount == 5,
              "CoreBridge 0x0E 非有限利用率置 nil 且 JSON 编码不崩溃：\(invalid)")
    }

    bridge.stop()
    niCheckBridgeCleared(niBridgeStatus(bridge), "stop 生命周期")
}

private func niCANPayload(
    _ ratio: Float,
    busOff: UInt32 = 7,
    txFull: UInt32 = 9,
    rxError: UInt8 = 1,
    txError: UInt8 = 2
) -> Data {
    var payload = ByteWriter()
    payload.f32be(ratio)
    payload.u32be(busOff)
    payload.u32be(txFull)
    payload.u8(rxError)
    payload.u8(txError)
    return payload.data
}

private func niCANShortAndMalformedTagTests() {
    let idOnlyData = Data([0x00, 0x01, 0x01, 0x00, 0x31, 0x0C, 0x40, 0x00, 0x01, 0x0E])
    let idOnly = NICodec.decodeResponse(idOnlyData)
    check(Array(idOnlyData) == [0x00, 0x01, 0x01, 0x00, 0x31, 0x0C, 0x40, 0x00, 0x01, 0x0E],
          "#358 原始样本保持为合法 8 字节头 + 01 0e")
    check(idOnly != nil, "只有 0x0E ID 的自洽短标签不使整个应答失效")
    check(idOnly?.presentTags.contains(0x0E) == false,
          "只有 0x0E ID 时不发布默认零 CAN 样本")

    let complete = niCANPayload(0.5)
    check(complete.count == 14, "CAN 金样本载荷为 14 字节")
    for length in 1...3 {
        let packet = niTelemetryPacket(tags: [(0x0E, Data(complete.prefix(length)))])
        check(packet.presentTags.contains(0x0E) == false,
              "利用率只有 \(length) 字节时不发布 CAN 样本")
    }
    for length in 4..<14 {
        let packet = niTelemetryPacket(tags: [(0x0E, Data(complete.prefix(length)))])
        check(packet.presentTags.contains(0x0E) == false,
              length == 4 ? "只有完整利用率、没有计数时不发布 CAN 样本" : "CAN 载荷截到 \(length) 字节时不发布部分计数")
        check(packet.can == CANMetrics(),
              "CAN 载荷截到 \(length) 字节时字段保持未发布默认值")
    }

    var oversized = complete
    oversized.append(0)
    let oversizedPacket = niTelemetryPacket(tags: [(0x0E, oversized)])
    check(oversizedPacket.presentTags.contains(0x0E) == false,
          "15 字节未知 CAN 布局不伪造成 14 字节样本")

    for ratio in [Float(0), 0.5, 1.0] {
        let packet = niTelemetryPacket(tags: [(0x0E, niCANPayload(ratio))])
        check(packet.presentTags.contains(0x0E), "完整 CAN 样本发布利用率 \(ratio)")
        check(packet.can.utilizationPercent == ratio, "合法利用率 \(ratio) 保持 0–1 原始比例")
        check(packet.can.busOffCount == 7 && packet.can.txFullCount == 9
              && packet.can.rxErrorCount == 1 && packet.can.txErrorCount == 2,
              "完整 CAN 样本的四个计数字段有效：\(ratio)")
    }
    let legalBytes = niTelemetryData(tags: [(0x0E, complete)])
    check(Array(legalBytes.suffix(16)) == [
        0x0F, 0x0E, 0x3F, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x09, 0x01, 0x02,
    ], "完整 0.5 CAN 样本逐字节匹配 0f 0e + 14 字节载荷")

    let bare = niTelemetryPacket()
    check(bare.presentTags.isEmpty && bare.can == CANMetrics(),
          "整个 CAN 标签未出现时只是无本轮样本，不伪造标签存在")

    for invalid in [Float.nan, .infinity, -.infinity] {
        let packet = niTelemetryPacket(tags: [(0x0E, niCANPayload(invalid))])
        check(packet.presentTags.contains(0x0E) && !packet.can.utilizationPercent.isFinite,
              "结构完整的非有限利用率 \(invalid) 保留缺测语义，不回退为零")
        check(packet.can.busOffCount == 7 && packet.can.txFullCount == 9,
              "非有限利用率不丢弃同标签计数：\(invalid)")
    }

    var declaredTooLong = niTelemetryData()
    declaredTooLong.append(contentsOf: [0x0F, 0x0E, 0x3F, 0x00, 0x00, 0x00])
    check(NICodec.decodeResponse(declaredTooLong) == nil,
          "CAN 标签声明长度越过报文末尾时拒绝损坏报文")
    var zeroLength = niTelemetryData()
    zeroLength.append(contentsOf: [0x00, 0x0E])
    check(NICodec.decodeResponse(zeroLength) == nil,
          "CAN 标签 size=0 属于损坏报文")
}

private func niCANDuplicateAndMixedTagTests() {
    let first = niCANPayload(0.5, busOff: 7, txFull: 9)
    let short = Data(first.prefix(3))
    let second = niCANPayload(0.75, busOff: 8, txFull: 10)

    let validThenShort = niTelemetryPacket(tags: [(0x0E, first), (0x0E, short)])
    check(validThenShort.presentTags.contains(0x0E)
          && validThenShort.can.utilizationPercent == 0.5
          && validThenShort.can.busOffCount == 7,
          "有效重复标签后的短标签不覆盖已解码样本")

    let shortThenValid = niTelemetryPacket(tags: [(0x0E, short), (0x0E, second)])
    check(shortThenValid.presentTags.contains(0x0E)
          && shortThenValid.can.utilizationPercent == 0.75
          && shortThenValid.can.busOffCount == 8,
          "短标签后的完整重复标签正常发布")

    let twoValid = niTelemetryPacket(tags: [(0x0E, first), (0x0E, second)])
    check(twoValid.can.utilizationPercent == 0.75 && twoValid.can.busOffCount == 8,
          "两个完整重复 CAN 标签保持最后完整样本语义")

    let mixed = niTelemetryPacket(tags: [
        (0x06, niTelemetryHex("0000000002758000")),
        (0x0E, short),
        (0x05, niTelemetryHex(rio2CPUPayload)),
    ])
    check(mixed.presentTags.contains(0x0E) == false, "混合报文中的短 CAN 标签不发布零值")
    check(mixed.presentTags.contains(0x06) && mixed.ramFreeBytes == 0x0275_8000,
          "短 CAN 标签前的合法 RAM 标签保留")
    check(mixed.presentTags.contains(0x05) && mixed.cpu.cores == rio2TelemetryCores(),
          "短 CAN 标签后的合法 CPU 标签保留")
}

// MARK: 隔离 UDP 回环的应答器
//
// 只绑 127.0.0.1 上的临时端口（port 为 0 时由系统分配），不碰任何固定端口。它对描述符做过的每一个动作都经
// NITelemetryResponderSockets 走：默认是真的 SocketCompat 调用，换成 NITelemetryResponderProbe，就能把应答线程
// 钉在某一个真调用之前、记下每个调用的先后。#409 的回归靠这一点钉出确定的交错。
//
// 生命周期（#409）：描述符归应答线程一个人所有。start() 开好交给它，之后只在它退出时关，而且只关一次；
// stop() 不碰描述符，只请它退出、把它从轮询等待里叫醒，等它的线程体返回才回来。线程体返回前的次序是定死的：
// 摘下并关掉两个描述符 → 活线程数减一、通知 onWorkerExit → 标成关闭。stop() 等的就是最后这一下，所以它回来的时候
// 线程体里已经没有一句会碰描述符的代码，端口也已经交还。之后 stop() 再等一小会儿，等内核把这条线程从进程里拆掉。
// 等待都有上限：两个套接字都是非阻塞的，线程不会卡在系统调用里；stop() 最多等 limit 这么久。等不到只有两种情况，
// 都返回 false，描述符仍归应答线程，由它退出时自己关——那时不能由别的线程去关，编号可能已经分给了别人的东西。

/// 应答器对描述符做的全部动作
private struct NITelemetryResponderSockets {
    /// 一次接收的结果：count 不大于 0 表示没收到东西
    struct Received {
        var count: Int
        var source: SocketCompat.Address
    }

    var receive: (_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Received
    var send: (_ fd: Int32, _ data: Data, _ destination: SocketCompat.Address) -> Int
    var shutdown: (_ fd: Int32) -> Void
    var close: (_ fd: Int32) -> Void

    /// 真的 SocketCompat 调用
    static var live: NITelemetryResponderSockets {
        NITelemetryResponderSockets(
            receive: { fd, buffer, count in
                var source = SocketCompat.emptyAddress()
                return Received(count: SocketCompat.receiveFrom(fd, buffer, count, &source), source: source)
            },
            send: { fd, data, destination in
                var destination = destination
                return SocketCompat.sendDatagram(fd, data, &destination)
            },
            shutdown: { SocketCompat.shutdownReadWrite($0) },
            close: { SocketCompat.closeSocket($0) })
    }
}

/// 活着的应答线程条数。全进程的应答器共用一本账：线程体开始执行时加一，返回之前减一
private enum NITelemetryResponderWorkers {
    private static let lock = NSLock()
    private static var live = 0

    static var count: Int { lock.lock(); defer { lock.unlock() }; return live }
    static func enter() { lock.lock(); live += 1; lock.unlock() }
    static func leave() { lock.lock(); live -= 1; lock.unlock() }
}

#if os(Windows)
// WinSDK 里带强制转换的宏（SYNCHRONIZE、WAIT_OBJECT_0、INVALID_HANDLE_VALUE）不保证能导入，按头文件的值写
private let niTelemetryWindowsSynchronize: DWORD = 0x0010_0000
private let niTelemetryWindowsWaitObject0: DWORD = 0

/// 这条线程是不是已经退完了。线程对象一被触发就是退完了，不管还有没有谁握着它的句柄；
/// 按线程号开它，开不出来（线程对象已经没了）也算退完了
private func niTelemetryWindowsThreadTerminated(_ id: DWORD) -> Bool {
    guard let handle = OpenThread(niTelemetryWindowsSynchronize, false, id) else { return true }
    defer { _ = CloseHandle(handle) }
    return WaitForSingleObject(handle, 0) == niTelemetryWindowsWaitObject0
}

/// 本进程此刻还没退完的线程号（工具帮助快照）。快照打不开返回 nil。
/// 快照里带着已经退了、线程对象还没销毁的线程，所以逐个再问一遍
private func niTelemetryWindowsThreadIDs() -> [DWORD]? {
    guard let snapshot = CreateToolhelp32Snapshot(DWORD(TH32CS_SNAPTHREAD), 0),
          UInt(bitPattern: snapshot) != UInt.max else { return nil }
    defer { _ = CloseHandle(snapshot) }
    var entry = THREADENTRY32()
    entry.dwSize = DWORD(MemoryLayout<THREADENTRY32>.size)
    var ids: [DWORD] = []
    let process = GetCurrentProcessId()
    var more = Thread32First(snapshot, &entry)
    while more {
        if entry.th32OwnerProcessID == process && !niTelemetryWindowsThreadTerminated(entry.th32ThreadID) {
            ids.append(entry.th32ThreadID)
        }
        more = Thread32Next(snapshot, &entry)
    }
    return ids
}
#endif

/// 应答线程在操作系统里的身份。线程体返回之后，内核还要一小会儿才把这条线程从进程里拆掉；
/// stop() 拿它等到线程真的没了才回去，这样 stop() 返回之后数进程线程数的不会多数出一条
private struct NITelemetryResponderThreadIdentity {
    #if os(Windows)
    let id: DWORD

    /// 只能在应答线程自己身上取
    static func current() -> NITelemetryResponderThreadIdentity { .init(id: GetCurrentThreadId()) }

    /// 开不出线程对象，或者线程对象已经被触发，都是退掉了
    var isGone: Bool { niTelemetryWindowsThreadTerminated(id) }

    func release() {}
    #elseif os(Linux)
    /// 这条线程在 /proc 里的那一项，比如 "4242/task/4243"；取不到是空串
    let taskPath: String

    /// 只能在应答线程自己身上取。/proc/thread-self 指向调用线程自己的那一项。
    /// 不取线程号：SYS_gettid 的宏不在 Swift 的 Glibc 模块里（实体主机上编不过），gettid() 的包装 glibc 2.30 才有
    static func current() -> NITelemetryResponderThreadIdentity {
        var buffer = [CChar](repeating: 0, count: 64)
        let length = readlink("/proc/thread-self", &buffer, buffer.count - 1)
        guard length > 0, length < buffer.count - 1 else { return .init(taskPath: "") }
        return .init(taskPath: String(cString: buffer))
    }

    /// 线程退掉之后，/proc 里它的那一项就没了（实体主机上实测：线程体返回之后不到 0.01 毫秒）。
    /// 取不到路径的时候判不了：按退掉了算，不让 stop() 空等到头
    var isGone: Bool { taskPath.isEmpty || access("/proc/\(taskPath)", F_OK) != 0 }

    func release() {}
    #else
    let port: mach_port_t

    /// 只能在应答线程自己身上取。它给出的是这个端口的一份引用，之后要 release()
    static func current() -> NITelemetryResponderThreadIdentity { .init(port: mach_thread_self()) }

    /// 线程退掉之后，它自己的这个端口只剩一个 dead name。类型值照 mach/port.h 的 MACH_PORT_TYPE：
    /// 1 左移 (right + 16) 位，dead name 的 right 是 4；那两个宏带强制转换，导不进来，这里按定义写
    var isGone: Bool {
        var type: mach_port_type_t = 0
        return mach_port_type(mach_task_self_, port, &type) != KERN_SUCCESS || type == mach_port_type_t(1) << 20
    }

    func release() { _ = mach_port_deallocate(mach_task_self_, port) }
    #endif
}

private final class NITelemetryLoopbackResponder: @unchecked Sendable {
    enum Lifecycle {
        /// 刚建出来，什么都没开
        case idle
        /// start() 正在开套接字、绑端口
        case starting
        /// 应答线程在跑
        case running
        /// 两个描述符都关了，应答线程的线程体也返回了。之后不再变
        case closed
    }

    /// stop() 默认最多等应答线程这么久。线程里的套接字都是非阻塞的，等的只是它从一次轮询等待里醒来
    static let defaultStopWait: TimeInterval = 5
    /// 线程体返回之后，等内核把这条线程拆掉的上限
    private static let terminationWait: TimeInterval = 0.25
    /// 没收到东西时，隔这么久再看一次套接字
    private static let pollInterval: TimeInterval = 0.005

    /// 一把锁连带条件变量，守住下面这些共享字段。stop() 和轮询等待都靠它叫醒对方
    private let condition = NSCondition()
    private var lifecycle: Lifecycle = .idle
    private var stopRequested = false
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var response: Data
    /// 应答线程的身份。stop() 从这条线程自己身上调的时候不能等自己
    private var workerID: ObjectIdentifier?
    /// 应答线程在操作系统里的身份。它退掉、也被 stop() 等到之后交还，交还后是 nil
    private var workerIdentity: NITelemetryResponderThreadIdentity?
    private let requestedPort: UInt16
    private let sockets: NITelemetryResponderSockets
    private let onWorkerExit: () -> Void
    /// 绑上的口。只在 start() 返回 true 之后有意义
    private(set) var port: UInt16 = 0

    /// port 为 0 时由系统分配
    init(response: Data, port: UInt16 = 0,
         sockets: NITelemetryResponderSockets = .live, onWorkerExit: @escaping () -> Void = {}) {
        self.response = response
        self.requestedPort = port
        self.sockets = sockets
        self.onWorkerExit = onWorkerExit
    }

    var state: Lifecycle {
        condition.lock()
        defer { condition.unlock() }
        return lifecycle
    }

    /// 两个描述符都关了，应答线程的线程体也返回了
    var isReleased: Bool { state == .closed }

    /// 只能起一次：起过（成败都算）或者停过，再起返回 false，什么都不碰
    func start() -> Bool {
        condition.lock()
        guard lifecycle == .idle else {
            condition.unlock()
            return false
        }
        lifecycle = .starting
        condition.unlock()

        // 套接字在锁外开。开不出来、设不成非阻塞、绑不上口：只关自己刚开出来的那两个，再标成关闭。线程还没起，没人跟它抢
        let rx = SocketCompat.udpSocket()
        let tx = rx >= 0 ? SocketCompat.udpSocket() : -1
        var local: SocketCompat.Address?
        if rx >= 0, tx >= 0, SocketCompat.setNonBlocking(rx), SocketCompat.setNonBlocking(tx) {
            var address = SocketCompat.loopbackAddress(port: requestedPort)
            if SocketCompat.bindSocket(rx, &address) == 0 { local = SocketCompat.localAddress(rx) }
        }
        guard let local else {
            release(rx, tx)
            markClosed()
            return false
        }

        condition.lock()
        rxSock = rx
        txSock = tx
        port = SocketCompat.port(of: local)
        lifecycle = .running
        let thread = Thread { [self] in workerBody() }
        thread.name = "matchsticks.driverstaion.tests.ni-telemetry-loopback-responder"
        thread.start()
        condition.unlock()
        return true
    }

    func setResponse(_ next: Data) {
        condition.lock()
        response = next
        condition.unlock()
    }

    /// 停下。回来时两个描述符已经关掉、应答线程的线程体也已经返回，而且内核已经把这条线程从进程里拆掉了，
    /// 不可能再有这个应答器的套接字调用，数进程线程数也不会多数出一条。
    /// 返回 false：等满 limit 应答线程还没退完，或者是以应答线程自己的身份调的（等自己就是死锁，所以不等）。
    /// 两种情况下描述符都还在应答线程手里，由它退出时关；之后再来 stop() 接着等，已经关了就直接返回 true
    @discardableResult
    func stop(waitingAtMost limit: TimeInterval = NITelemetryLoopbackResponder.defaultStopWait) -> Bool {
        condition.lock()
        stopRequested = true
        condition.broadcast()                                             // 把停在轮询等待里的应答线程叫醒
        if lifecycle == .idle { lifecycle = .closed }
        let fromWorker = workerID == ObjectIdentifier(Thread.current)
        let deadline = Date().addingTimeInterval(limit)
        while lifecycle != .closed && !fromWorker {
            if !condition.wait(until: deadline) { break }                 // 等满了
        }
        let closed = lifecycle == .closed
        let identity = closed ? workerIdentity : nil
        condition.unlock()
        if let identity {
            awaitTermination(of: identity, until: deadline)
        }
        return closed
    }

    /// 线程体已经返回，等内核把这条线程拆掉（本机实测中位 10 微秒、最慢约 0.25 毫秒）。
    /// 这一段另有上限，哪一端判不准也最多多等这么久，不占 stop() 的限额；到头了照旧回去。
    /// 线程没了之后交还它的身份（macOS 上是端口引用）；几个 stop() 同时在等，也只交还一次
    private func awaitTermination(of identity: NITelemetryResponderThreadIdentity, until deadline: Date) {
        let until = min(deadline, Date().addingTimeInterval(Self.terminationWait))
        while !identity.isGone && Date() < until {
            Thread.sleep(forTimeInterval: 0.0002)
        }
        condition.lock()
        if workerIdentity != nil && identity.isGone {
            identity.release()
            workerIdentity = nil
        }
        condition.unlock()
    }

    /// 应答线程的线程体。退出的次序是定死的，见文件头：描述符只在这里关，关一次；活线程数减一、通知 onWorkerExit
    /// 都在标成关闭之前，stop() 等的是最后那一下
    private func workerBody() {
        NITelemetryResponderWorkers.enter()
        condition.lock()
        workerID = ObjectIdentifier(Thread.current)
        workerIdentity = .current()
        condition.unlock()
        serveLoop()
        condition.lock()
        let rx = rxSock
        let tx = txSock
        rxSock = -1
        txSock = -1
        condition.unlock()
        release(rx, tx)
        NITelemetryResponderWorkers.leave()
        onWorkerExit()
        markClosed()
    }

    /// 每一轮先在锁里看一眼：停了就出去，没停才带着这一轮要用的两个描述符和应答内容去收发。收与发都在锁外，
    /// 套接字都是非阻塞的，不会卡住；stop() 来了也不去动这两个描述符，只等这一轮做完
    private func serveLoop() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            condition.lock()
            let shouldStop = stopRequested
            let current = response
            let rx = rxSock
            let tx = txSock
            condition.unlock()
            if shouldStop { return }

            let received = sockets.receive(rx, &buffer, buffer.count)
            if received.count <= 0 {
                condition.lock()
                if !stopRequested { _ = condition.wait(until: Date().addingTimeInterval(Self.pollInterval)) }
                condition.unlock()
                continue
            }
            guard NICodec.decodeControl(Data(buffer[0..<received.count])) != nil else { continue }
            _ = sockets.send(tx, current, received.source)
        }
    }

    /// 关掉这两个描述符，接收的那个先中断再关。调用方是它们当时的唯一主人：刚开出来还没交出去，或者应答线程正在退出
    private func release(_ rx: Int32, _ tx: Int32) {
        if rx >= 0 {
            sockets.shutdown(rx)
            sockets.close(rx)
        }
        if tx >= 0 {
            sockets.close(tx)
        }
    }

    private func markClosed() {
        condition.lock()
        lifecycle = .closed
        condition.broadcast()
        condition.unlock()
    }
}

private final class NITelemetryResponseEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var sequences: Set<UInt16> = []

    func record(_ event: DSClient.Event) {
        guard case .response(let packet) = event else { return }
        lock.lock()
        sequences.insert(packet.seq)
        lock.unlock()
    }

    func contains(_ seq: UInt16) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sequences.contains(seq)
    }
}

private func niTelemetryWait(_ timeout: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    } while Date() < deadline
    return condition()
}

private func niCANShortTagLoopbackTests() {
    let normal = niTelemetryData(seq: 2, tags: [(0x0E, niCANPayload(0.5, busOff: 7, txFull: 9))])
    let responder = NITelemetryLoopbackResponder(response: normal)
    guard responder.start() else {
        check(false, "#358 回环应答器绑定 127.0.0.1 临时端口")
        return
    }

    let client = DSClient()
    let bridge = CoreBridge(client: client)
    let events = NITelemetryResponseEvents()
    client.eventHandler = { event in
        bridge.handleClientEvent(event)
        events.record(event)
    }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = responder.port
        $0.responsePort = 0
        $0.tcpPort = 0
    }
    client.start()
    defer {
        bridge.stop()
        responder.stop()
        check(responder.isReleased && NITelemetryResponderWorkers.count == 0,
              "#358 回环应答器：收尾的 stop() 返回那一刻应答器已关闭、应答线程已经退出（状态 \(responder.state)，还活着 \(NITelemetryResponderWorkers.count) 条）")
    }

    check(niTelemetryWait(4.0) {
        events.contains(2) && niBridgeStatus(bridge).canUtilizationPercent == 0.5
    }, "隔离 UDP 回环：完整 0.5 样本经 DSClient 到 CoreBridge")

    responder.setResponse(niTelemetryData(seq: 3, tags: [(0x0E, Data())]))
    check(niTelemetryWait(2.0) { events.contains(3) }, "隔离 UDP 回环：01 0e 异常报文实际到达")
    let abnormal = niBridgeStatus(bridge)
    check(abnormal.canUtilizationPercent == 0.5 && abnormal.canBusOffCount == 7,
          "隔离 UDP 回环：异常报文不写成真实零并保留旧样本")

    responder.setResponse(niTelemetryData(seq: 4))
    check(niTelemetryWait(2.0) { events.contains(4) }, "隔离 UDP 回环：裸头报文实际到达")
    let bare = niBridgeStatus(bridge)
    check(bare.canUtilizationPercent == 0.5 && bare.canBusOffCount == 7,
          "隔离 UDP 回环：裸头保留旧样本")

    responder.setResponse(niTelemetryData(
        seq: 5,
        tags: [(0x0E, niCANPayload(0.75, busOff: 8, txFull: 10))]
    ))
    check(niTelemetryWait(2.0) {
        events.contains(5) && niBridgeStatus(bridge).canUtilizationPercent == 0.75
    }, "隔离 UDP 回环：新完整样本替换旧缓存")
    let refreshed = niBridgeStatus(bridge)
    check(refreshed.canBusOffCount == 8 && refreshed.canTxFullCount == 10,
          "隔离 UDP 回环：新样本计数同步更新")
}

private func niCANShortTagCacheTests() {
    let bridge = CoreBridge(client: DSClient())
    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.2")))
    bridge.handleClientEvent(.response(niTelemetryPacket(tags: [(0x0E, Data())])))
    let initialShort = niBridgeStatus(bridge)
    check(initialShort.canUtilizationPercent == nil
          && initialShort.canBusOffCount == nil && initialShort.canTxFullCount == nil,
          "首个样本就是短标签时 CoreBridge 保持缺测而非真实零")

    let full = niCANPayload(0.5, busOff: 7, txFull: 9)
    let replacement = niCANPayload(0.75, busOff: 8, txFull: 10)
    bridge.handleClientEvent(.response(niTelemetryPacket(seq: 2, tags: [(0x0E, full)])))
    let normal = niBridgeStatus(bridge)
    check(normal.canUtilizationPercent == 0.5 && normal.canBusOffCount == 7,
          "连续序列：正常 CAN 样本发布")

    bridge.handleClientEvent(.response(niTelemetryPacket(seq: 3, tags: [(0x0E, Data(full.prefix(2)))])))
    let abnormal = niBridgeStatus(bridge)
    check(abnormal.canUtilizationPercent == 0.5 && abnormal.canBusOffCount == 7,
          "连续序列：异常短标签保留最近完整样本")

    bridge.handleClientEvent(.response(niTelemetryPacket(seq: 4)))
    let bare = niBridgeStatus(bridge)
    check(bare.canUtilizationPercent == 0.5 && bare.canBusOffCount == 7,
          "连续序列：裸头保留正常轮转缓存")

    bridge.handleClientEvent(.response(niTelemetryPacket(seq: 5, tags: [(0x0E, replacement)])))
    let refreshed = niBridgeStatus(bridge)
    check(refreshed.canUtilizationPercent == 0.75 && refreshed.canBusOffCount == 8
          && refreshed.canTxFullCount == 10,
          "连续序列：新正常样本替换旧缓存")

    bridge.handleClientEvent(.response(niTelemetryPacket(
        seq: 6,
        tags: [(0x0E, niCANPayload(0, busOff: 0, txFull: 0))]
    )))
    let legitimateZero = niBridgeStatus(bridge)
    check(legitimateZero.canUtilizationPercent == 0 && legitimateZero.canBusOffCount == 0,
          "完整零利用率与零计数仍是真实样本")
    bridge.stop()
}

// MARK: 应答器的生命周期（#409）
//
// #409 的交错：应答线程读到 stopped == false、放开锁，还没去收；另一条线程 stop() 把两个描述符关掉、置成 -1，
// stop() 已经返回，应答线程这才去收，拿到的是 -1。这里用探针把应答线程钉在那一点上，钉住了再去 stop()，
// 每次运行都是同一个交错。修没修好只认探针记下的序号：stop() 返回之后没有新的收发；每一次收发用的都是还开着的
// 描述符；套接字调用都在线程退出之前，线程退出在 stop() 返回之前；两个描述符各关一次；同一个口当场能重绑。
// 线程那一项分三层：应答线程自己的账（NITelemetryResponderWorkers）在 stop() 返回那一刻必须是 0；
// 每一轮按线程标识认出应答线程是哪一条，stop() 返回那一刻它必须已经不在进程里——stop() 等到内核把线程拆掉才回来；
// 都停完之后，全进程的线程数、套接字数不长过启动前。
// 描述符按归属认：挂在本夹具端口上的套接字才算夹具的，不按全进程的 fd 号和个数差比。

/// 多个线程都要读的开关
private final class NITelemetryResponderFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() { lock.lock(); raised = true; lock.unlock() }
    var isRaised: Bool { lock.lock(); defer { lock.unlock() }; return raised }
}

/// 替应答器记下它对描述符做过的每一个动作，真调用照做（描述符是真的开了、关了）。
/// 每个动作记一个全局递增的序号，谁先谁后只认它；另外记下动作发生时 stop() 是不是已经返回。
/// parkNext 把接下来那一次收或发钉住：应答线程进了门先报到的信号量，等放行才做真调用——它就这样停在
/// 「已经取得这一轮的运行许可、还没碰描述符」的那一点上。放行最多等 10 秒，等不到自己接着走，不把测试挂死。
private final class NITelemetryResponderProbe: @unchecked Sendable {
    enum Park: Equatable { case receive, send }
    enum Action: String {
        case receive = "接收", send = "发送", shutdown = "中断", close = "关闭"
        case workerExit = "线程退出", stopReturned = "stop 返回"
    }

    struct Event: CustomStringConvertible {
        let seq: Int
        let action: Action
        let fd: Int32
        /// 收发的返回值与错误码；别的动作没有，恒为 0
        var result = 0
        var error: Int32 = 0
        /// 这个动作发生时 stop() 已经返回
        let afterStop: Bool

        var description: String {
            var text = "#\(seq) \(action.rawValue)"
            if fd >= 0 { text += "（fd \(fd)）" } else if action == .receive || action == .send { text += "（fd -1）" }
            if action == .receive || action == .send {
                text += result >= 0 ? "→\(result)" : "→\(result)，errno \(error)"
            }
            return afterStop ? text + "［stop 返回之后］" : text
        }
    }

    private static let socketActions: Set<Action> = [.receive, .send, .shutdown, .close]
    private static let dataActions: Set<Action> = [.receive, .send]

    private let lock = NSLock()
    private var events: [Event] = []
    private var nextSeq = 1
    private var stopReturnedSeq: Int?
    /// 还没到的钉子
    private var parked: Park?
    /// 已经停在信号量上的那一次调用
    private var held = false
    let callEntered = DispatchSemaphore(value: 0)
    private let callMayProceed = DispatchSemaphore(value: 0)

    var sockets: NITelemetryResponderSockets {
        let live = NITelemetryResponderSockets.live
        return NITelemetryResponderSockets(
            receive: { [self] fd, buffer, count in
                if takePark(.receive) { hold() }
                let began = record(.receive, fd: fd)
                let received = live.receive(fd, buffer, count)
                finish(began, result: received.count)
                return received
            },
            send: { [self] fd, data, destination in
                if takePark(.send) { hold() }
                let began = record(.send, fd: fd)
                let sent = live.send(fd, data, destination)
                finish(began, result: sent)
                return sent
            },
            shutdown: { [self] fd in
                record(.shutdown, fd: fd)
                live.shutdown(fd)
            },
            close: { [self] fd in
                record(.close, fd: fd)
                live.close(fd)
            })
    }

    func parkNext(_ park: Park) {
        lock.lock()
        parked = park
        lock.unlock()
    }

    /// 放行被钉住的那一次调用
    func release() {
        lock.lock()
        let outstanding = parked != nil || held
        parked = nil
        held = false
        lock.unlock()
        if outstanding { callMayProceed.signal() }
    }

    /// stop() 返回了。从这一刻起记下的动作都带上「stop 返回之后」
    func markStopReturned() {
        lock.lock()
        defer { lock.unlock() }
        stopReturnedSeq = append(.stopReturned).seq
    }
    func workerExited() {
        lock.lock()
        defer { lock.unlock() }
        _ = append(.workerExit)
    }

    var all: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func events(of actions: Set<Action>) -> [Event] { all.filter { actions.contains($0.action) } }

    func count(of action: Action) -> Int { events(of: [action]).count }

    /// stop() 返回之后才开始的那几次收发
    var dataCallsAfterStop: [Event] { events(of: Self.dataActions).filter(\.afterStop) }

    /// 套接字调用都在线程退出之前，线程退出在 stop() 返回之前
    var exitsBeforeStopReturns: Bool {
        guard let exit = events(of: [.workerExit]).first,
              let stop = events(of: [.stopReturned]).first else { return false }
        return events(of: Self.socketActions).allSatisfy { $0.seq < exit.seq } && exit.seq < stop.seq
    }

    var timeline: String { all.map(\.description).joined(separator: " → ") }

    /// 这次调用是不是被钉的那一个：是的话记下「已到」，由调用方去等放行
    private func takePark(_ park: Park) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard parked == park else { return false }
        parked = nil
        held = true
        return true
    }

    private func hold() {
        callEntered.signal()
        _ = callMayProceed.wait(timeout: .now() + .seconds(10))
        lock.lock()
        held = false
        lock.unlock()
    }

    @discardableResult
    private func record(_ action: Action, fd: Int32 = -1) -> Event {
        lock.lock()
        defer { lock.unlock() }
        return append(action, fd: fd)
    }

    /// 调用方已持锁
    private func append(_ action: Action, fd: Int32 = -1) -> Event {
        let event = Event(seq: nextSeq, action: action, fd: fd, afterStop: stopReturnedSeq != nil)
        nextSeq += 1
        events.append(event)
        return event
    }

    /// 真调用回来之后补上返回值。错误码在真调用之后立刻取，中间不夹别的代码
    private func finish(_ event: Event, result: Int) {
        let error: Int32 = result < 0 ? SocketCompat.lastError : 0
        lock.lock()
        defer { lock.unlock() }
        events[event.seq - 1].result = result
        events[event.seq - 1].error = error
    }
}

/// 等到这条线程跑完；超时返回 false
private func niTelemetryJoin(_ thread: Thread, limit: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while Date() < deadline && !thread.isFinished { Thread.sleep(forTimeInterval: 0.002) }
    return thread.isFinished
}

/// 绑在回环临时端口上的一个 UDP 套接字：往应答器送控制包，也收它的应答
private func niTelemetryBoundSocket() -> Int32 {
    let fd = SocketCompat.udpSocket()
    guard fd >= 0 else { return -1 }
    var address = SocketCompat.loopbackAddress(port: 0)
    guard SocketCompat.bindSocket(fd, &address) == 0 else {
        SocketCompat.closeSocket(fd)
        return -1
    }
    return fd
}

private func niTelemetryControlPacket(seq: UInt16) -> Data {
    NICodec.controlPacket(seq: seq, control: ControlWord(), request: RequestWord(), alliance: .red1, joysticks: [])
}

private func niTelemetrySend(_ data: Data, from fd: Int32, to port: UInt16) -> Bool {
    var destination = SocketCompat.loopbackAddress(port: port)
    return SocketCompat.sendDatagram(fd, data, &destination) > 0
}

/// 在 limit 秒内等一个数据报；等不到返回 nil
private func niTelemetryReceive(_ fd: Int32, limit: TimeInterval) -> Data? {
    let seconds = Int(limit)
    guard SocketCompat.setReceiveTimeout(fd, seconds: seconds, microseconds: Int((limit - Double(seconds)) * 1_000_000)) else {
        return nil
    }
    var buffer = [UInt8](repeating: 0, count: 2048)
    let received = SocketCompat.receive(fd, &buffer, buffer.count)
    return received > 0 ? Data(buffer[0..<received]) : nil
}

/// stop() 一返回就往同一个口上重绑的结果
private enum NITelemetryRebind: Equatable {
    /// 当场绑上
    case rebound
    /// 绑不上，是本进程自己的套接字还占着这个口：没放干净
    case heldByOwnSocket
    /// 绑不上，本进程已经没有套接字在这个口上：别的进程恰好拿到了同一个号，只记一笔
    case foreignHolder
    /// 探针自己开不出套接字，判不了
    case unknown
}

/// 往 127.0.0.1 的这个口上绑一个新套接字，绑上就关掉：nil 表示当场绑上，否则是 errno
private func niTelemetryBindProbe(port: UInt16) -> Int32? {
    let probe = SocketCompat.udpSocket()
    guard probe >= 0 else { return -1 }
    var address = SocketCompat.loopbackAddress(port: port)
    let failure: Int32? = SocketCompat.bindSocket(probe, &address) == 0 ? nil : SocketCompat.lastError
    SocketCompat.closeSocket(probe)
    return failure
}

#if !os(Windows)
/// 本进程此刻挂在这个回环口上的套接字
private func niTelemetryOwnSockets(on port: UInt16) -> [Int] {
    nt4OpenSocketDescriptors()
        .filter { SocketCompat.localAddress(Int32($0)).map { SocketCompat.port(of: $0) == port } ?? false }
        .sorted()
}
#endif

private func niTelemetryRebind(port: UInt16) -> NITelemetryRebind {
    guard let failure = niTelemetryBindProbe(port: port) else { return .rebound }
    guard failure == SocketCompat.eaddrinuse else { return .unknown }
    // Windows 上没有描述符表可查：绑不上就按没放干净算（runner 上没有别的进程在抢号）
    #if os(Windows)
    return .heldByOwnSocket
    #else
    return niTelemetryOwnSockets(on: port).isEmpty ? .foreignHolder : .heldByOwnSocket
    #endif
}

/// 重绑这一项算不算过：当场绑上算过；被别的进程拿走了号只记一笔，也算过。本进程的套接字还占着、探针自己失灵，不过
private func niTelemetryRebindSucceeded(_ rebind: NITelemetryRebind) -> Bool {
    rebind == .rebound || rebind == .foreignHolder
}

/// 本进程此刻的线程标识集合：macOS 是线程在整个生命期里不变的编号（thread_info 的 THREAD_IDENTIFIER_INFO），
/// Linux 是 /proc 里的线程号，Windows 是还没退完的线程的线程号。量不到返回 nil。
/// 每一轮启动前、运行中、停下之后各取一次，用来认出哪一个是这一轮的应答线程——
/// 进程里别的子系统的线程随时在来去，只比个数会被它们带偏
private func niTelemetryThreadIDs() -> Set<UInt64>? {
    #if os(Windows)
    return niTelemetryWindowsThreadIDs().map { Set($0.map(UInt64.init)) }
    #elseif os(Linux)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task")) ?? []
    return names.isEmpty ? nil : Set(names.compactMap { UInt64($0) })
    #else
    var threads: thread_act_array_t?
    var count = mach_msg_type_number_t(0)
    guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return nil }
    defer {
        _ = vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)),
                          vm_size_t(Int(count)) * vm_size_t(MemoryLayout<thread_t>.stride))
    }
    var ids = Set<UInt64>()
    for index in 0..<Int(count) {
        // 不拿端口名当身份：引用交还之后，同一个名字可能分给别的线程
        var info = thread_identifier_info()
        var infoCount = mach_msg_type_number_t(MemoryLayout<thread_identifier_info>.size / MemoryLayout<integer_t>.size)
        let known = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                thread_info(threads[index], thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &infoCount)
            } == KERN_SUCCESS
        }
        if known { ids.insert(info.thread_id) }
        _ = mach_port_deallocate(mach_task_self_, threads[index])      // task_threads 给的每个线程端口的那份引用都要交还
    }
    return ids
    #endif
}

private func niTelemetryThreadCount() -> Int? {
    niTelemetryThreadIDs().map { $0.count }
}

/// 本进程此刻打开的套接字个数。Windows 上量不到，返回 nil
private func niTelemetrySocketCount() -> Int? {
    #if os(Windows)
    return nil
    #else
    return nt4OpenSocketDescriptors().count
    #endif
}

/// 两个描述符各关闭一次
private func niTelemetryClosedEachOnce(_ probe: NITelemetryResponderProbe) -> Bool {
    let closes = probe.events(of: [.close])
    return closes.count == 2 && closes.allSatisfy { $0.fd >= 0 } && closes.first?.fd != closes.last?.fd
}

/// stop() 返回那一刻的核对（调用前先 probe.markStopReturned()）。只认探针记下的序号
private func niResponderCheckStopped(_ probe: NITelemetryResponderProbe,
                                     responder: NITelemetryLoopbackResponder, label: String) {
    let late = probe.dataCallsAfterStop
    check(late.isEmpty, "\(label)：stop() 返回之后没有新的收发调用（\(late.count) 次：\(probe.timeline)）")
    let alive = NITelemetryResponderWorkers.count
    check(alive == 0, "\(label)：stop() 返回那一刻应答线程已经退出（还活着 \(alive) 条）")
    check(responder.isReleased, "\(label)：stop() 返回时应答器已经关闭（状态 \(responder.state)）")
    let dataCalls = probe.events(of: [.receive, .send])
    check(dataCalls.allSatisfy { $0.fd >= 0 }, "\(label)：每一次收发用的都是还开着的描述符（\(probe.timeline)）")
    check(niTelemetryClosedEachOnce(probe), "\(label)：两个描述符各关闭一次（\(probe.timeline)）")
    check(probe.exitsBeforeStopReturns,
          "\(label)：套接字调用都在线程退出之前，线程退出在 stop() 返回之前（\(probe.timeline)）")
    check(niTelemetryRebindSucceeded(niTelemetryRebind(port: responder.port)), "\(label)：stop() 一返回，同一个口当场能重绑")
    #if !os(Windows)
    // 收的那个套接字绑在这个口上，按口认得出；发的那个没绑地址，只认关闭记录
    let onPort = niTelemetryOwnSockets(on: responder.port)
    check(onPort.isEmpty, "\(label)：stop() 返回那一刻本进程已经没有套接字挂在这个口上（\(onPort)）")
    #endif
    print("  #409 时序（\(label)）：\(probe.timeline)")
}

/// 把应答线程钉在某一个真套接字调用之前，另一条线程去 stop()。park 决定钉在哪：.receive 就是 #409 的那个窗口
/// （线程已经取得这一轮的运行许可，还没碰描述符）；.send 是收完一个合法控制包、应答还没发出去
private func niResponderStopWhileParked(_ park: NITelemetryResponderProbe.Park, label: String) {
    let response = niTelemetryData(seq: 2, tags: [(0x0E, niCANPayload(0.5, busOff: 7, txFull: 9))])
    let probe = NITelemetryResponderProbe()
    let responder = NITelemetryLoopbackResponder(response: response, sockets: probe.sockets, onWorkerExit: probe.workerExited)
    let returned = NITelemetryResponderFlag()
    var stopper: Thread?
    var sender: Int32 = -1
    defer {
        probe.release()
        responder.stop()
        if let stopper { _ = niTelemetryJoin(stopper, limit: 5) }
        if sender >= 0 { SocketCompat.closeSocket(sender) }
    }
    probe.parkNext(park)
    guard responder.start() else {
        check(false, "#409 \(label)：应答器绑上回环临时端口")
        return
    }
    if park == .send {
        sender = niTelemetryBoundSocket()
        guard sender >= 0, niTelemetrySend(niTelemetryControlPacket(seq: 1), from: sender, to: responder.port) else {
            check(false, "#409 \(label)：测试往应答器送出一个合法控制包")
            return
        }
    }
    check(probe.callEntered.wait(timeout: .now() + .seconds(5)) == .success,
          "#409 \(label)：应答线程已经取得这一轮的运行许可，停在真套接字调用之前")
    check(NITelemetryResponderWorkers.count == 1, "#409 \(label)：这时应答线程活着")
    let thread = Thread {
        responder.stop()
        probe.markStopReturned()
        returned.raise()
    }
    thread.name = "matchsticks.driverstaion.tests.ni-telemetry-responder-stopper"
    thread.start()
    stopper = thread
    // 给 stop() 50 毫秒去露出「不等应答线程就返回」的那一面。这不是在等谁退出：应答线程此刻正被钉着
    Thread.sleep(forTimeInterval: 0.05)
    check(!returned.isRaised, "#409 \(label)：应答线程还停在这一轮里时 stop() 不返回")
    probe.release()
    check(niTelemetryJoin(thread, limit: 5) && returned.isRaised, "#409 \(label)：放行之后 stop() 返回")
    if park == .send, sender >= 0 {
        let reply = niTelemetryReceive(sender, limit: 2)
        check(reply == response, "#409 \(label)：放行后那一次应答真的发出来了")
    }
    niResponderCheckStopped(probe, responder: responder, label: "#409 \(label)")
}

/// 多条线程各自交回的结果
private final class NITelemetryResponderOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    func append(_ value: Bool) { lock.lock(); values.append(value); lock.unlock() }
    var all: [Bool] { lock.lock(); defer { lock.unlock() }; return values }
}

/// 应答线程里那次 stop() 的结果
private final class NITelemetryResponderStopAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var attempted = false
    private var released = false
    private var seconds: TimeInterval = 0

    func record(released: Bool, seconds: TimeInterval) {
        lock.lock()
        attempted = true
        self.released = released
        self.seconds = seconds
        lock.unlock()
    }
    var hasAttempted: Bool { lock.lock(); defer { lock.unlock() }; return attempted }
    var hasReleased: Bool { lock.lock(); defer { lock.unlock() }; return released }
    var elapsed: TimeInterval { lock.lock(); defer { lock.unlock() }; return seconds }
}

/// 让应答线程里的代码够得着还没建出来的应答器
private final class NITelemetryResponderLateReference: @unchecked Sendable {
    weak var responder: NITelemetryLoopbackResponder?
}

/// 等不到就回来，而且不去碰描述符：应答线程被钉住时 stop(waitingAtMost:) 等满就返回 false，两个描述符还开着，
/// 也没有谁去关；放行之后它自己退出、自己关，之后再来 stop() 立刻返回 true
private func niResponderStopWaitIsBounded() {
    let label = "#409 等待有上限"
    let probe = NITelemetryResponderProbe()
    let responder = NITelemetryLoopbackResponder(
        response: niTelemetryData(), sockets: probe.sockets, onWorkerExit: probe.workerExited)
    defer {
        probe.release()
        responder.stop()
    }
    probe.parkNext(.receive)
    guard responder.start(), probe.callEntered.wait(timeout: .now() + .seconds(5)) == .success else {
        check(false, "\(label)：应答线程停在真套接字调用之前")
        return
    }
    let socketsHeld = niTelemetrySocketCount()
    let began = Date()
    let released = responder.stop(waitingAtMost: 0.2)
    let elapsed = Date().timeIntervalSince(began)
    // 「报还没关闭」和「等满了才回来」分开判，失败时看得出是哪一个。下界留 50 毫秒容差：stop() 的截止时刻在 began 之后才取，
    // 按构造不会早回；但 NSCondition.wait(until:) 的超时换算和 Date() 的读数都有误差（Windows 上计时器粒度粗），
    // 量出来比限额小几毫秒是正常的，贴着 0.2 判会把它当成提前返回（#439）
    check(!released && !responder.isReleased,
          "\(label)：应答线程退不完，stop() 报还没关闭（返回 \(released)，状态 \(responder.state)）")
    check(elapsed >= 0.15 && elapsed < 5,
          "\(label)：stop() 等满 0.2 秒才回来（等了 \(String(format: "%.3f", elapsed)) 秒）")
    check(probe.events(of: [.shutdown, .close]).isEmpty && NITelemetryResponderWorkers.count == 1
              && niTelemetrySocketCount() == socketsHeld,
          "\(label)：等不到的时候没有谁去关描述符，应答线程和两个套接字都还在")
    probe.release()
    check(niTelemetryWait(5, { responder.isReleased }), "\(label)：放行之后应答线程自己退出、自己关")
    check(niTelemetryClosedEachOnce(probe) && NITelemetryResponderWorkers.count == 0,
          "\(label)：放行之后两个描述符各关闭一次，没有应答线程留下（\(probe.timeline)）")
    let again = Date()
    check(responder.stop() && Date().timeIntervalSince(again) < 1, "\(label)：已经关闭之后再 stop() 立刻返回 true")
    check(niTelemetryRebindSucceeded(niTelemetryRebind(port: responder.port)), "\(label)：口也交还了")
}

/// 从应答线程自己身上 stop()：等自己就是死锁，所以不等，当场回来报还没关闭；线程体接着走完，退出时自己关
private func niResponderStopFromWorker() {
    let label = "#409 应答线程自己 stop"
    let probe = NITelemetryResponderProbe()
    let attempt = NITelemetryResponderStopAttempt()
    let reference = NITelemetryResponderLateReference()
    var sockets = probe.sockets
    let plainReceive = sockets.receive
    sockets.receive = { fd, buffer, count in
        let began = Date()
        let released = reference.responder?.stop(waitingAtMost: 5) ?? false
        attempt.record(released: released, seconds: Date().timeIntervalSince(began))
        return plainReceive(fd, buffer, count)
    }
    let responder = NITelemetryLoopbackResponder(
        response: niTelemetryData(), sockets: sockets, onWorkerExit: probe.workerExited)
    reference.responder = responder
    guard responder.start() else {
        check(false, "\(label)：应答器绑上回环临时端口")
        return
    }
    check(niTelemetryWait(5, { attempt.hasAttempted }), "\(label)：应答线程在第一次收之前调了一次 stop()")
    check(!attempt.hasReleased && attempt.elapsed < 1,
          "\(label)：从应答线程自己身上 stop() 不等自己，当场回来报还没关闭（返回 \(attempt.hasReleased)，等了 \(String(format: "%.3f", attempt.elapsed)) 秒）")
    check(niTelemetryWait(5, { responder.isReleased }), "\(label)：线程体接着走完，退出时自己关")
    check(niTelemetryClosedEachOnce(probe) && NITelemetryResponderWorkers.count == 0,
          "\(label)：两个描述符各关闭一次，没有应答线程留下（\(probe.timeline)）")
    check(responder.stop(), "\(label)：之后测试线程再 stop() 立刻返回 true")
}

/// 几条线程同时 stop()：都返回，描述符还是各关一次，没有应答线程留下
private func niResponderRepeatedStop() {
    let label = "#409 连续 stop"
    let probe = NITelemetryResponderProbe()
    let responder = NITelemetryLoopbackResponder(
        response: niTelemetryData(), sockets: probe.sockets, onWorkerExit: probe.workerExited)
    guard responder.start(), niTelemetryWait(3, { NITelemetryResponderWorkers.count == 1 }) else {
        responder.stop()
        check(false, "\(label)：应答器起来")
        return
    }
    let stoppers = 4
    let outcomes = NITelemetryResponderOutcomes()
    let threads = (0..<stoppers).map { _ -> Thread in
        let thread = Thread {
            outcomes.append(responder.stop())
        }
        thread.name = "matchsticks.driverstaion.tests.ni-telemetry-responder-stopper"
        thread.start()
        return thread
    }
    let joined = threads.map { niTelemetryJoin($0, limit: 5) }
    probe.markStopReturned()
    check(joined.allSatisfy { $0 } && outcomes.all.count == stoppers && outcomes.all.allSatisfy { $0 },
          "\(label)：\(stoppers) 条线程同时 stop()，都返回 true（返回 \(outcomes.all)）")
    check(responder.isReleased, "\(label)：都返回之后应答器是关闭状态（状态 \(responder.state)）")
    check(niTelemetryClosedEachOnce(probe), "\(label)：同时来、连着来，两个描述符还是各关闭一次（\(probe.timeline)）")
    let alive = NITelemetryResponderWorkers.count
    check(alive == 0, "\(label)：都返回之后没有应答线程活着（还活着 \(alive) 条）")
    check(probe.dataCallsAfterStop.isEmpty, "\(label)：stop() 返回之后没有新的收发调用")
    check(niTelemetryRebindSucceeded(niTelemetryRebind(port: responder.port)), "\(label)：同一个口当场能重绑")
}

/// 还没启动就 stop()
private func niResponderStopBeforeStart() {
    let label = "#409 尚未启动"
    let probe = NITelemetryResponderProbe()
    let responder = NITelemetryLoopbackResponder(
        response: niTelemetryData(), sockets: probe.sockets, onWorkerExit: probe.workerExited)
    let stopped = responder.stop()
    check(stopped && responder.isReleased && probe.all.isEmpty && NITelemetryResponderWorkers.count == 0,
          "\(label)：还没启动就 stop() 返回 true，不碰任何描述符，也没有线程（返回 \(stopped)，探针记下 \(probe.all.count) 个动作）")
    let started = responder.start()
    check(!started && probe.all.isEmpty && NITelemetryResponderWorkers.count == 0 && responder.isReleased,
          "\(label)：停过的应答器不再启动：不起线程，也不留描述符（start 返回 \(started)，探针记下 \(probe.all.count) 个动作）")
}

/// 启动失败：口被占着，绑不上
private func niResponderStartFailure() {
    let label = "#409 启动失败"
    let holder = niTelemetryBoundSocket()
    guard holder >= 0, let held = SocketCompat.localAddress(holder).map({ SocketCompat.port(of: $0) }), held != 0 else {
        check(false, "\(label)：测试先占住一个回环临时端口")
        if holder >= 0 { SocketCompat.closeSocket(holder) }
        return
    }
    defer { SocketCompat.closeSocket(holder) }
    let probe = NITelemetryResponderProbe()
    let responder = NITelemetryLoopbackResponder(
        response: niTelemetryData(), port: held, sockets: probe.sockets, onWorkerExit: probe.workerExited)
    let started = responder.start()
    check(!started, "\(label)：口被占着时 start() 返回 false")
    check(responder.port == 0, "\(label)：没绑上就不公布端口")
    check(responder.isReleased && NITelemetryResponderWorkers.count == 0, "\(label)：没绑上就不起线程，直接是关闭状态")
    check(niTelemetryClosedEachOnce(probe), "\(label)：开出来的两个套接字各关闭一次（\(probe.timeline)）")
    let stopped = responder.stop()
    let restarted = responder.start()
    check(stopped && !restarted && niTelemetryClosedEachOnce(probe) && probe.events(of: [.receive, .send]).isEmpty
              && NITelemetryResponderWorkers.count == 0,
          "\(label)：之后的 stop() 返回 true，再一次 start() 返回 false，都不碰描述符、不起线程（\(probe.timeline)）")
}

/// 多轮启停：每一轮起来、真收下一个控制包并回一个应答、停掉、当场核对，下一轮就在同一个口上再起
private func niResponderStartStopRounds() {
    let label = "#409 多轮启停"
    let rounds = 12
    let response = niTelemetryData(seq: 2, tags: [(0x0E, niCANPayload(0.5, busOff: 7, txFull: 9))])
    // 发送端整组共用，先开好再取基线：它自己不算夹具留下的
    let sender = niTelemetryBoundSocket()
    defer { if sender >= 0 { SocketCompat.closeSocket(sender) } }
    let threadsBefore = niTelemetryThreadCount()
    let socketsBefore = niTelemetrySocketCount()
    var port: UInt16 = 0

    var started = 0
    var rebound = 0
    var foreign = 0
    var aliveAtReturn = 0
    var threadSamples = 0
    /// 认出了应答线程是哪一条的轮数，以及 stop() 返回那一刻它已经不在进程里的轮数
    var attributedRounds = 0
    var workerGoneAtReturn = 0
    /// 只作诊断：全进程线程数整个回到这一轮启动前的轮数。别的子系统的线程恰好在某一轮里来去，那一轮就对不上
    var threadsBackAtReturn = 0
    var lateCalls = 0
    var closeFaults = 0
    var orderFaults = 0
    var heldAtReturn = 0
    // Windows 上没有描述符表可查：按端口认套接字、数全进程套接字这两项不量
    #if !os(Windows)
    var rxOffPortWhileRunning = 0
    var rxOnPortAtReturn = 0
    var socketDeltasWhileRunning: Set<Int> = []
    var socketDeltasAtReturn: Set<Int> = []
    #else
    let socketDeltasWhileRunning: Set<Int> = [], socketDeltasAtReturn: Set<Int> = []
    #endif

    check(sender >= 0, "\(label)：测试的发送端绑上回环临时端口")
    for _ in 0..<rounds {
        let threadsBeforeRound = niTelemetryThreadIDs()
        let probe = NITelemetryResponderProbe()
        let responder = NITelemetryLoopbackResponder(
            response: response, port: port, sockets: probe.sockets, onWorkerExit: probe.workerExited)
        guard responder.start() else {
            responder.stop()
            if port == 0 {
                check(false, "\(label)：系统分配的口上应答器起得来")
            } else {
                // 同一个口上没起来：上一轮要是没放干净，本进程此刻还挂着它的套接字；没有就是别的进程拿了号
                #if os(Windows)
                check(false, "\(label)：上一轮停了之后，同一个口上起得来")
                #else
                let left = niTelemetryOwnSockets(on: port)
                check(left.isEmpty, "\(label)：同一个口上再起不来时，本进程已经没有套接字占着它（\(left)）")
                if left.isEmpty { foreign += 1 }
                #endif
                port = 0
            }
            continue
        }
        started += 1
        guard niTelemetryWait(3, { NITelemetryResponderWorkers.count == 1 }) else {
            check(false, "\(label)：第 \(started) 轮应答线程起来")
            responder.stop()
            port = responder.port
            continue
        }
        let seq = UInt16(started)
        let served = sender >= 0 && niTelemetryWait(3) {
            _ = niTelemetrySend(niTelemetryControlPacket(seq: seq), from: sender, to: responder.port)
            Thread.sleep(forTimeInterval: 0.005)
            return probe.count(of: .send) > 0
        }
        check(served, "\(label)：第 \(started) 轮应答器收下控制包、回了应答")
        // 认出这一轮应答线程是哪一条：运行中有、启动前没有的线程标识恰好多出一个，那一个就是它。
        // 多出不止一个（别的子系统恰好这时起了线程）或者一个都没多出（标识被复用），这一轮就认不出，不硬判
        let born = niTelemetryThreadIDs()?.subtracting(threadsBeforeRound ?? [])
        let workerThread = born?.count == 1 ? born?.first : nil
        #if !os(Windows)
        // 运行中，本进程恰有一个套接字挂在这个口上：收的那个。发的那个没绑地址，按端口认不出，只认关闭记录
        if niTelemetryOwnSockets(on: responder.port).count != 1 { rxOffPortWhileRunning += 1 }
        if let socketsBefore { socketDeltasWhileRunning.insert((niTelemetrySocketCount() ?? 0) - socketsBefore) }
        #endif
        responder.stop()
        probe.markStopReturned()
        if NITelemetryResponderWorkers.count != 0 { aliveAtReturn += 1 }
        if let threadsBeforeRound, let atReturn = niTelemetryThreadIDs() {
            threadSamples += 1
            if atReturn == threadsBeforeRound { threadsBackAtReturn += 1 }
            if let workerThread {
                attributedRounds += 1
                if !atReturn.contains(workerThread) { workerGoneAtReturn += 1 }
            }
        }
        #if !os(Windows)
        if let socketsBefore { socketDeltasAtReturn.insert((niTelemetrySocketCount() ?? 0) - socketsBefore) }
        if !niTelemetryOwnSockets(on: responder.port).isEmpty { rxOnPortAtReturn += 1 }
        #endif
        lateCalls += probe.dataCallsAfterStop.count
        if !niTelemetryClosedEachOnce(probe) { closeFaults += 1 }
        if !probe.exitsBeforeStopReturns { orderFaults += 1 }
        switch niTelemetryRebind(port: responder.port) {
        case .rebound: rebound += 1
        case .foreignHolder: foreign += 1
        case .heldByOwnSocket: heldAtReturn += 1
        case .unknown: break
        }
        port = responder.port
    }

    check(started > 0, "\(label)：至少有一轮起来了（\(started) 轮）")
    check(aliveAtReturn == 0,
          "\(label)：每一轮 stop() 返回那一刻应答线程都已退出（\(started) 轮里 \(aliveAtReturn) 轮还活着）")
    check(attributedRounds > 0 && workerGoneAtReturn == attributedRounds,
          "\(label)：认得出应答线程的每一轮，stop() 返回那一刻它的线程已经不在进程里（\(threadSamples) 轮里认得出 \(attributedRounds) 轮，其中 \(workerGoneAtReturn) 轮已经不在）")
    check(lateCalls == 0, "\(label)：所有轮次加起来，stop() 返回之后没有新的收发调用（\(lateCalls) 次）")
    check(closeFaults == 0 && orderFaults == 0,
          "\(label)：每一轮两个描述符各关一次，而且都在线程退出之前、线程退出在 stop() 返回之前（关闭不对 \(closeFaults) 轮，先后不对 \(orderFaults) 轮）")
    check(heldAtReturn == 0, "\(label)：没有哪一轮停下之后，本进程的套接字还占着那个口（\(heldAtReturn) 轮）")
    #if !os(Windows)
    check(rxOffPortWhileRunning == 0,
          "\(label)：每一轮运行中，本进程恰有一个套接字挂在这个口上（\(started) 轮里 \(rxOffPortWhileRunning) 轮不是）")
    check(rxOnPortAtReturn == 0,
          "\(label)：每一轮 stop() 返回那一刻，本进程已经没有套接字挂在这个口上（\(started) 轮里 \(rxOnPortAtReturn) 轮还有）")
    #endif
    check(rebound > 0 && rebound + foreign == started,
          "\(label)：每停一次，同一个口当场能再绑上（\(started) 轮里 \(rebound) 轮当场绑上，\(foreign) 轮被别的进程拿走了号）")
    let threadsNow = niTelemetryThreadCount()
    let threadsSettled = threadsBefore.map { before in niTelemetryWait(3) { niTelemetryThreadCount().map { $0 <= before } ?? false } } ?? true
    check(threadsSettled,
          "\(label)：都停完之后，全进程的线程数不长过启动前（启动前 \(threadsBefore.map(String.init) ?? "量不到")，现在 \(threadsNow.map(String.init) ?? "量不到")）")
    let socketsNow = niTelemetrySocketCount()
    let socketsSettled = socketsBefore.map { before in niTelemetryWait(3) { niTelemetrySocketCount().map { $0 <= before } ?? false } } ?? true
    check(socketsSettled,
          "\(label)：都停完之后，全进程的套接字数不长过启动前（启动前 \(socketsBefore.map(String.init) ?? "量不到")，现在 \(socketsNow.map(String.init) ?? "量不到")）")
    print("  #409 多轮启停：\(started) 轮；stop() 返回那一刻应答线程还活着 \(aliveAtReturn) 轮，"
        + "认得出应答线程的 \(attributedRounds)/\(threadSamples) 轮里它的线程已经不在进程里 \(workerGoneAtReturn) 轮（全进程线程数整个回到启动前 \(threadsBackAtReturn) 轮，只作诊断）；"
        + "同一个口当场重绑 \(rebound) 轮、被别的进程拿走号 \(foreign) 轮、本进程套接字占着 \(heldAtReturn) 轮；"
        + "全进程套接字数相对启动前：运行中 \(socketDeltasWhileRunning.sorted())，stop() 返回那一刻 \(socketDeltasAtReturn.sorted())；"
        + "线程数 \(threadsBefore.map(String.init) ?? "量不到")→\(threadsNow.map(String.init) ?? "量不到")，套接字数 \(socketsBefore.map(String.init) ?? "量不到")→\(socketsNow.map(String.init) ?? "量不到")")
}

func niTelemetryResponderLifecycleTests() {
    niResponderStopWhileParked(.receive, label: "已取得运行许可、尚未接收")
    niResponderStopWhileParked(.send, label: "已收下控制包、尚未发送")
    niResponderRepeatedStop()
    niResponderStopWaitIsBounded()
    niResponderStopFromWorker()
    niResponderStopBeforeStart()
    niResponderStartFailure()
    niResponderStartStopRounds()
}

func niTelemetryRotationTests() {
    niRealTelemetrySampleTests()
    niCANShortAndMalformedTagTests()
    niCANDuplicateAndMixedTagTests()
    niCANShortTagCacheTests()
    niCANShortTagLoopbackTests()
    niCoreBridgeRotationTests()
}
