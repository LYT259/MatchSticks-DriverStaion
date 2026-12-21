// DSCoreRoomBenchEvidence — 联机练习房间 5A 联测驱动的证据分析：读各实例的控制包记录，算切点与关键时刻。
//
// 纯计算：不起进程、不碰套接字，只依赖 Foundation。联测驱动 DSCoreRoomBench 与回归测试 DSCoreTests 共用这一份实现，
// 所以拿已知时间戳写的确定性用例，测的就是联测事后分析真正跑的那段代码。
// 时间一律是系统单调时钟的纳秒读数（同机各进程读的是同一个钟），换成毫秒只在最后一步。
import Foundation

/// 控制环发出的一个控制包：发送系统调用之后立刻取的时刻，加上从包里解出的使能位与模式。
public struct ControlPacket: Equatable, Sendable {
    public var at: UInt64
    public var enabled: Bool
    /// NI 模式字的低两位：0 = Teleop，2 = Auto。
    public var mode: Int

    public init(at: UInt64, enabled: Bool, mode: Int) {
        self.at = at
        self.enabled = enabled
        self.mode = mode
    }
}

/// 一个实例的控制包记录在一段时间窗口里的读数。control.jsonl 里还有应答包与 TCP 帧，这里只取控制包。
///
/// 除了控制包本身，还记下这份记录哪里不对劲：解析不了的行、缺时间戳的控制包、判读不了的包、时间逆序。
/// 「不该有使能包」的判定（NoEnableCheck）先看这些：记录站不住，数出来的 0 个使能包不能算数。
public struct ControlRecordRead: Equatable, Sendable {
    /// 窗口 [from, to] 内能判读的控制包，按记录里的先后，也就是时间先后。
    public var packets: [ControlPacket] = []
    /// 读到的文件里解析不了的行数。不分方向也不分窗口：坏行没法确定时刻，整份记录都得打折看。
    public var unparseableLines = 0
    /// 标了 controlOut 却没有可用时刻（缺时间戳、不是数、或者大得离谱）的行数，同样不分窗口。
    public var missingTimestamp = 0
    /// 整份记录（不限窗口）里相邻两个控制包时间逆序的处数。控制环是单线程按序写的，时刻只会单调前进；
    /// 逆序说明有包的时刻被改过或写坏了——比如把一个使能包的时刻改成遥远的将来，好让它落在所有窗口之外。
    public var reversedTimestamps = 0
    /// 窗口内有时刻、但判读不了的控制包（没有使能位或模式）。实例解码失败的包就是这么记的。只留时刻。
    public var unreadable: [UInt64] = []
    /// 窗口内相邻两个控制包时间逆序的处数。
    public var outOfOrder = 0
    /// 读到的文件个数（读不到的不算）。
    public var files = 0
    /// 整份记录（不限窗口）最后一个能判读的控制包时刻；一个都没有时为 nil。
    public var lastPacketAt: UInt64?

    public init() {}

    /// 把读数收窄到 [from, to]：控制包与判读不了的时刻都只留窗口里的，时间逆序按窗口里相邻的两包重数；
    /// 坏行与缺时间戳不分窗口，照旧带着。
    public func narrowed(from: UInt64, to: UInt64) -> ControlRecordRead {
        var read = self
        read.packets = packets.filter { $0.at >= from && $0.at <= to }
        read.unreadable = unreadable.filter { $0 >= from && $0 <= to }
        var outOfOrder = 0
        var previous: UInt64?
        for at in read.packets.map(\.at) {
            if let last = previous, at < last { outOfOrder += 1 }
            previous = at
        }
        read.outOfOrder = outOfOrder
        return read
    }
}

public enum ControlRecord {
    /// 依次读各文件，合起来取窗口 [from, to]（两端都算在内）里的控制包。实例重启过的话每次进程各写一份文件，按启动先后给。
    /// 读不到的文件当作空的。
    public static func read(files: [String], from: UInt64, to: UInt64) -> ControlRecordRead {
        var read = ControlRecordRead()
        for path in files { read = append(read, file: path, from: from, to: to) }
        return read
    }

    /// 整份记录（不限窗口）最后一个能判读的控制包时刻；一个都没有时为 nil。
    public static func lastPacket(at files: [String]) -> UInt64? { read(files: files, from: UInt64.max, to: UInt64.max).lastPacketAt }

    private static func append(_ read: ControlRecordRead, file path: String, from: UInt64, to: UInt64) -> ControlRecordRead {
        var read = read
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return read }
        read.files += 1
        var previousInWindow: UInt64?
        var previousInFile: UInt64?
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            // 整行先过一遍 JSON：被截断的行认不出方向，先按方向筛会把它漏掉
            guard parse(String(line)) != nil else { read.unparseableLines += 1; continue }
            guard line.contains("\"dir\":\"controlOut\"") else { continue }
            // 时刻只认 2^63 以内的非负整数（系统单调时钟离这个上限还有几百年）：承重的相减都落在有符号 64 位里，离谱的读数按「没有可用的时刻」处理
            guard let at = integer("t", in: line), at < UInt64(1) << 63 else { read.missingTimestamp += 1; continue }
            // 整份文件的先后只看一眼有没有倒退：落在窗口之外的包也要看，否则把时刻改得离谱就能把一个使能包藏到所有窗口之外
            if let previous = previousInFile, at < previous { read.reversedTimestamps += 1 }
            previousInFile = at
            guard let enabled = boolean("enabled", in: line), let mode = integer("mode", in: line), mode <= 3 else {
                if at >= from, at <= to { read.unreadable.append(at) }
                continue
            }
            read.lastPacketAt = max(read.lastPacketAt ?? at, at)
            guard at >= from, at <= to else { continue }
            if let previous = previousInWindow, at < previous { read.outOfOrder += 1 }
            previousInWindow = at
            read.packets.append(ControlPacket(at: at, enabled: enabled, mode: Int(mode)))
        }
        return read
    }

    private static func parse(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return object as? [String: Any]
    }

    // 承重的三个字段按文本原样取，不走 NSNumber 的桥接：各平台的桥接规则不一样（macOS 上数字 1 也能当布尔值用），
    // 而判据必须三端一致。记录是本驱动按固定格式写的（键排序、没有空格、整数不带小数点），按文本取是确定的。

    /// `"名字":` 后面紧跟着的那一段。
    private static func tail(_ name: String, in line: Substring) -> Substring? {
        guard let range = line.range(of: "\"\(name)\":") else { return nil }
        return line[range.upperBound...]
    }

    /// 只认 true / false 两个字面量。
    private static func boolean(_ name: String, in line: Substring) -> Bool? {
        guard let tail = tail(name, in: line) else { return nil }
        if tail.hasPrefix("true") { return true }
        if tail.hasPrefix("false") { return false }
        return nil
    }

    /// 只认不带引号、不带小数点的非负整数。
    private static func integer(_ name: String, in line: Substring) -> UInt64? {
        guard let tail = tail(name, in: line) else { return nil }
        let digits = tail.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 19, digits.endIndex == tail.endIndex || tail[digits.endIndex] == "," || tail[digits.endIndex] == "}" else { return nil }
        return UInt64(digits)
    }
}

/// 一局里四个切点的首个控制包，外加窗口里的包数。
public struct ControlEdges: Equatable, Sendable {
    /// 首个 Auto 使能包。
    public var autoEnable: UInt64?
    /// 其后的首个失能包。全员跑完的局里是过渡段开始；中途被本机停机或门禁拦下的实例，是它这一局的第一个失能包。
    public var transitionDisable: UInt64?
    /// 其后的首个 Teleop 使能包。
    public var teleopEnable: UInt64?
    /// 其后的首个失能包。
    public var endDisable: UInt64?
    public var enabledPackets = 0
    public var packets = 0

    public init() {}

    public static func compute(_ packets: [ControlPacket]) -> ControlEdges {
        var edges = ControlEdges()
        for packet in packets {
            edges.packets += 1
            if edges.autoEnable == nil, packet.enabled, packet.mode == 2 { edges.autoEnable = packet.at }
            if let auto = edges.autoEnable, edges.transitionDisable == nil, packet.at > auto, !packet.enabled {
                edges.transitionDisable = packet.at
            }
            if let transition = edges.transitionDisable, edges.teleopEnable == nil, packet.at > transition, packet.enabled, packet.mode == 0 {
                edges.teleopEnable = packet.at
            }
            if let teleop = edges.teleopEnable, edges.endDisable == nil, packet.at > teleop, !packet.enabled {
                edges.endDisable = packet.at
            }
            if packet.enabled { edges.enabledPackets += 1 }
        }
        return edges
    }

    public func timestamp(for edge: ScheduleEdge) -> UInt64? {
        switch edge {
        case .start: return autoEnable
        case .transition: return transitionDisable
        case .teleop: return teleopEnable
        case .end: return endDisable
        }
    }
}

/// 一个关键时刻之后的首个失能包，以及它之后又出现的使能包。
public struct AfterMoment: Equatable, Sendable {
    public var firstDisabled: UInt64?
    /// 首个失能包之后又出现的使能包个数。「处理完之后不该再有使能包」数的是这一项；事件那一瞬还在使能的最后一个常规包不算。
    public var enabledAfterFirstDisable = 0

    public init() {}

    public static func compute(_ moment: UInt64, in packets: [ControlPacket]) -> AfterMoment {
        var after = AfterMoment()
        for packet in packets where packet.at >= moment {
            if packet.enabled {
                if let first = after.firstDisabled, packet.at > first { after.enabledAfterFirstDisable += 1 }
            } else if after.firstDisabled == nil {
                after.firstDisabled = packet.at
            }
        }
        return after
    }
}
