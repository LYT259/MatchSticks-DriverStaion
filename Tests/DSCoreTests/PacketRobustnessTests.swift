import Foundation
import DSCore

// MARK: 报文编解码防崩溃
//
// 红线 3：tag 长度防 UInt8 溢出、MRC 按钮字节按 64 截断。这些输入来自上层快照（FFI 调用方或
// 畸形 HID 数据），正常 HID 轮询不会产生；一旦出现，崩溃点在控制环线程上 = 立刻停发控制包。

/// 70 键手柄：声明数截到 64，字节数必须按截断后的声明数算（恰好 8 字节），其后的 POV 计数
/// 才不会被第 9 个按钮字节顶替。NI 与 MRC 两套编码器的手柄 tag 必须逐字节一致。
func mrcButtonBytesClampTo64Tests() {
    let js = JoystickData(axes: [0.25], buttonCount: 70, buttons: UInt64.max, povs: [90, 180])
    let ni = NICodec.controlPacket(seq: 3, control: ControlWord(), request: RequestWord(), alliance: .red1, joysticks: [js])
    let mrc = MRCPackets.controlPacket(seq: 3, control: MRCControlWord(), alliance: .red1, joysticks: [js])
    let golden: [UInt8] = [0x11, 0x0C, 0x01, 0x20, 0x40] + Array(repeating: 0xFF, count: 8) + [0x02, 0x00, 0x5A, 0x00, 0xB4]
    func hex(_ d: Data) -> String { d.map { String(format: "%02X", $0) }.joined(separator: " ") }
    check(Array(ni.dropFirst(6)) == golden, "NI：70 键手柄 tag = 声明 64、恰好 8 个按钮字节（got \(hex(ni.dropFirst(6)))）")
    check(Array(mrc.dropFirst(6)) == golden, "MRC：手柄 tag 与 NI 逐字节一致（got \(hex(mrc.dropFirst(6)))）")
    let decoded = MRCPackets.decodeControl(mrc)
    check(decoded?.joysticks.count == 1 && decoded?.joysticks.first?.buttonCount == 64
          && decoded?.joysticks.first?.buttons == UInt64.max && decoded?.joysticks.first?.povs == [90, 180],
          "MRC：70 键手柄解码后 64 个按钮位齐全，POV 不被多余的按钮字节顶掉")
}

/// 畸形手柄（300 轴 + 200 POV）：整 tag 远超 u8 长度字段。不得崩溃，且 tag 框架自洽、能解码。
func udpJoystickTagFitsOneByteLengthTests() {
    let huge = JoystickData(axes: Array(repeating: 0.5, count: 300), buttonCount: 12, buttons: 0,
                            povs: Array(repeating: 90, count: 200))
    let ni = NICodec.controlPacket(seq: 1, control: ControlWord(), request: RequestWord(), alliance: .red1, joysticks: [huge])
    // tag 总长 = size 字段 + 1（size 含 ID 字节）；截到上限时正好是 255 + 1
    check(Int(ni[6]) + 1 == ni.count - 6 && ni[6] == 0xFF, "NI：超长手柄 tag 截到 u8 上限，size 字段与实际字节数一致（\(ni.count - 6)）")
    if let js = NICodec.decodeControl(ni)?.joysticks.first {
        check(!js.axes.isEmpty && js.axes.allSatisfy { $0 > 0.4 },
              "NI：超长手柄保留的轴都是真实数据（\(js.axes.count) 轴）")
        check(js.povs.allSatisfy { $0 == 90 }, "NI：超长手柄保留的 POV 都是真实数据（\(js.povs.count) 个）")
    } else { check(false, "NI：超长手柄 tag 仍能解码出 1 个手柄") }

    let mrc = MRCPackets.controlPacket(seq: 1, control: MRCControlWord(), alliance: .red1, joysticks: [huge])
    check(Int(mrc[6]) + 1 == mrc.count - 6 && mrc[6] == 0xFF, "MRC：超长手柄 tag 截到 u8 上限，size 字段与实际字节数一致（\(mrc.count - 6)）")
    if let js = MRCPackets.decodeControl(mrc)?.joysticks.first {
        check(!js.axes.isEmpty && js.axes.allSatisfy { $0 > 0.4 },
              "MRC：超长手柄保留的轴都是真实数据（\(js.axes.count) 轴）")
    } else { check(false, "MRC：超长手柄 tag 仍能解码出 1 个手柄") }
}

/// 结构性预算：轴在前、POV 在后，放不下的丢弃，轴数 + POV 数总能满足 u8 长度。
func joystickTagBudgetTests() {
    let normal = NICodec.joystickTagBudget(axes: 9, buttonBytes: 2, povs: 2)
    check(normal.axes == 9 && normal.povs == 2, "手柄预算：正常手柄（9 轴 / 2 POV）原样保留")
    check(NICodec.joystickTagBudget(axes: 300, buttonBytes: 0, povs: 0).axes == 251,
          "手柄预算：没有按键与 POV 时最多 251 轴")
    check(NICodec.joystickTagBudget(axes: 0, buttonBytes: 8, povs: 200).povs == 121,
          "手柄预算：没有轴时 8 个按钮字节之外最多 121 个 POV")
    let mixed = NICodec.joystickTagBudget(axes: 200, buttonBytes: 8, povs: 200)
    check(mixed.axes == 200 && mixed.povs == 21, "手柄预算：200 轴 + 8 字节按键后只放得下 21 个 POV")
    check(NICodec.joystickTagBudget(axes: -3, buttonBytes: -1, povs: -5) == (0, 0), "手柄预算：负数输入夹到 0")
    for axes in [0, 1, 50, 240, 255, 400] {
        for buttons in [0, 1, 8] {
            for povs in [0, 1, 100, 300] {
                let budget = NICodec.joystickTagBudget(axes: axes, buttonBytes: buttons, povs: povs)
                let payload = 3 + buttons + budget.axes + 2 * budget.povs
                check(payload <= NICodec.maxUDPTagPayloadBytes && budget.axes >= 0 && budget.povs >= 0,
                      "手柄预算：axes=\(axes) buttons=\(buttons) povs=\(povs) → 载荷 \(payload) ≤ 上限")
            }
        }
    }
}

/// UDP tag 载荷超过 u8 上限：按框架截到 254 字节（size = 0xFF），不在 UInt8(count + 1) 处溢出。
func appendTagNeverOverflowsTests() {
    var w = ByteWriter()
    w.u16be(7); w.u8(NICodec.commVersion)
    NICodec.appendTag(0x01, Data(repeating: 0xAB, count: 400), to: &w)
    check(w.data.count == 3 + 256 && w.data[3] == 0xFF && w.data[4] == 0x01 && w.data[5] == 0xAB,
          "UDP tag：400 字节载荷截到 254 字节，size = 0xFF（共 \(w.data.count) 字节）")
    NICodec.appendTag(0x06, Data([1, 2, 3]), to: &w)
    check(Array(w.data.suffix(5)) == [0x04, 0x06, 1, 2, 3], "UDP tag：正常载荷不受截断影响")
}

/// 向对端已关闭的套接字写入不得终止进程。
/// Darwin 的 send 没有 MSG_NOSIGNAL：对端断开后的第二次写会向进程发 SIGPIPE，默认处置是直接终止
/// （exit 141）。NT4 客户端异常断开后的下一次 set()、TCP 1740 同一拍连发多个 tag 的窄竞态都能让
/// 整个 DS 进程消失。新建的套接字与 accept 得到的套接字都要覆盖。
func brokenPipeDoesNotKillProcessTests() {
    func freshPair() -> (client: Int32, server: Int32)? {
        let listener = SocketCompat.tcpSocket()
        guard listener >= 0 else { return nil }
        defer { SocketCompat.closeSocket(listener) }
        var address = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(listener, &address) == 0, SocketCompat.listenSocket(listener, backlog: 1) == 0,
              let local = SocketCompat.localAddress(listener) else { return nil }
        guard let client = socketConnect(host: "127.0.0.1", port: SocketCompat.port(of: local)) else { return nil }
        let server = SocketCompat.acceptSocket(listener)
        guard server >= 0 else { SocketCompat.closeSocket(client); return nil }
        return (client, server)
    }
    func survives(_ writer: Int32, peer: Int32, _ label: String) {
        SocketCompat.closeSocket(peer)                 // 对端先关
        _ = SocketCompat.sendData(writer, Data([1]))   // 第一次写通常成功，对端随后回 RST
        Thread.sleep(forTimeInterval: 0.15)
        let second = SocketCompat.sendData(writer, Data([2]))
        // Darwin 修复前进程在这里被 SIGPIPE 终止；修复后与 Linux（MSG_NOSIGNAL）一致返回 -1
        check(second == -1 || second == 1, "\(label)：第二次写返回 \(second)，进程仍在运行")
        SocketCompat.closeSocket(writer)
    }
    if let pair = freshPair() {
        survives(pair.server, peer: pair.client, "accept 得到的套接字")
    } else { check(false, "SIGPIPE：夹具连接失败（accepted）") }
    if let pair = freshPair() {
        survives(pair.client, peer: pair.server, "connect 建立的套接字")
    } else { check(false, "SIGPIPE：夹具连接失败（connected）") }
}

/// TCP 帧长是 u16：载荷超过 65534 字节与超长 OpMode 列表都不得到 UInt16(count + 1) 处崩溃。
func tcpFrameNeverOverflowsTests() {
    let big = NICodec.tcpFrame(id: 0x0E, payload: Data(repeating: 0x55, count: 70_000))
    let (frames, remainder) = NICodec.extractTCPFrames(from: big)
    check(frames.count == 1 && frames[0].id == 0x0E && frames[0].payload.count == 65_534 && remainder.isEmpty,
          "TCP 帧：超过 u16 上限的载荷截到 65534 字节")

    // OpMode 列表：255 条长名字条目。帧长不越界，条目逐条完整；超过 255 条时计数与实际条数一致。
    let long = String(repeating: "x", count: 255)
    let ops = (0..<300).map { MRCOpModeInfo(name: long, group: long, description: long, hash: UInt64($0) << 56) }
    let tag = MRCPackets.opModesTag(ops)
    let (opFrames, _) = NICodec.extractTCPFrames(from: tag)
    let decoded = opFrames.first.map { MRCPackets.decodeOpModes($0.payload) } ?? []
    check(tag.count <= 65_536 && opFrames.count == 1 && opFrames[0].id == 0x13,
          "MRC OpMode 列表：最多 255 条，整帧在 u16 上限内（\(tag.count) 字节）")
    check(decoded.count == 255 && decoded.first?.name.count == 64 && decoded.last?.hash == UInt64(254) << 56,
          "MRC OpMode 列表：300 条输入只编码前 255 条，条目逐条完整（\(decoded.count) 项）")
}
