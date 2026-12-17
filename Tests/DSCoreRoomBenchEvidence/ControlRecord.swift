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
public struct ControlRecordRead: Sendable {
    /// 窗口 [from, to] 内能判读的控制包（有时刻、使能位、模式），按记录里的先后，也就是时间先后。
    public var packets: [ControlPacket] = []

    public init(packets: [ControlPacket] = []) {
        self.packets = packets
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

    private static func append(_ read: ControlRecordRead, file path: String, from: UInt64, to: UInt64) -> ControlRecordRead {
        var read = read
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return read }
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.contains("\"dir\":\"controlOut\""), let record = parse(String(line)),
                  let at = (record["t"] as? NSNumber)?.uint64Value, at >= from, at <= to,
                  let enabled = record["enabled"] as? Bool, let mode = (record["mode"] as? NSNumber)?.intValue else { continue }
            read.packets.append(ControlPacket(at: at, enabled: enabled, mode: mode))
        }
        return read
    }

    private static func parse(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return object as? [String: Any]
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
