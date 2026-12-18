import Foundation

// MARK: - 使能诊断记录：格式与维护（每次「使能 → 失能」一份；JSON Lines，一行一条，UTF-8）
//
// 目的（ADR-0011）：意外断链 / 重连发生时，有逐 20ms 的收发时序可查，判断是 DS 侧、网络侧还是
// 机器人侧先停的。本文件只定义「记成什么样」；记录器见 SessionRecorder，是否上传由应用层的
// 共享开关决定——记录本身不受开关控制。
//
// 行类型（type 字段；键序固定，便于人工阅读与逐字节回归）：
//   begin     一次使能的开始与运行环境（manifest）
//   target    发送目标编号表（tick 编码用 4 bit 引用；记录中出现新目标时追加一行）
//   event     事件日志原文（DSModel.log 的每一行；t 为负 = 使能前的预卷）
//   mark      类型化标记（uiStall / estop / sleep / wake / linkUp / linkDown）
//   sample    1Hz 统计（丢包、电压、CPU、CAN、本机负载…）
//   ticks     20ms 收发时序，按「连续相同编码」游程压缩：[tick 数, 编码, 起始 t]
//   gap       节拍中断：kind=tick（相邻 tick 间隔超阈值）/ wall（墙钟跳变，如睡眠）
//   disabled  使能结束的瞬间与原因（之后进入尾段，继续记到重连或超时）
//   end       文件收尾：原因 + 汇总指标；缺这一行 = 上次运行异常退出
//
// 时间：t = 距按下使能的单调秒（3 位小数；预卷为负）；startedAt / endedAt / detectedAt 为
// Unix 毫秒（墙钟）。睡眠时单调钟停走，靠 gap(kind=wall) 与墙钟字段还原。
//
// 命名即契约：行类型、字段名、tick 编码位义随 format 版本冻结；改动须升 format 并同步接收端。

public enum SessionLogFormat {
    public static let formatVersion = 1
    public static let fileExtension = "mssession"

    /// 控制 tick 的名义周期（秒）；与 DSClient.Configuration.controlPeriod 默认值一致
    public static let tickPeriod: Double = 0.02
    /// 相邻 tick 间隔超过该值记一条 kind=tick 的 gap
    public static let tickGapThreshold: Double = 0.05
    /// 相邻两次 1Hz 落盘之间墙钟走过这么久，记一条 kind=wall 的 gap
    public static let wallGapThreshold: TimeInterval = 5
    /// 失能时链路已断：最多继续记录这么久等重连
    public static let tailAfterLinkLoss: TimeInterval = 30
    /// 失能时链路仍在：再记这么久就收尾
    public static let tailWhenConnected: TimeInterval = 3
    /// 失能之后这么久之内出现的看门狗 / 急停标记，算作这次使能的（应用层先落失能、后记标记）
    public static let endMarkWindow: TimeInterval = 0.5
    /// 预卷：按下使能之前保留的 tick 时序（秒）
    public static let preRollTicks: TimeInterval = 10
    public static let preRollSampleCount = 60
    public static let preRollEventCount = 300
    /// tick 环形缓冲容量（2048 × 20ms ≈ 41 秒：落盘定时器被拖延时的余量）
    public static let ringCapacity = 2048
    public static let maxEventCharacters = 2000
    /// 1Hz 采样的丢包告警线（%）：超过计入 summary.highLossSeconds
    public static let highLossPercent: Double = 20
    /// 本地保留：14 天 / 200 MB，先到先清
    public static let retentionDays: TimeInterval = 14 * 86_400
    public static let retentionBytes: Int64 = 200 * 1_048_576
    /// 被判为「上次运行没写完」的文件至少要有这么久的修改年龄（避开并行会话正在写的文件）
    public static let uncleanExitMinimumAge: TimeInterval = 10

    /// `MATCHSTICKS_DRIVER_STAION_SESSION_LOG=0`：使能诊断记录整体不启动（测试 / 排障用）。
    /// 只认最新前缀：旧别名不该意外关掉一个新功能。
    public static func disabledByEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        DSEnvironment.currentString("SESSION_LOG", environment: environment) == "0"
    }
}

// MARK: tick 编码

/// 一个控制 tick 的收发快照，压成一个小整数：
/// bit0 = 控制包发出成功；bit1 = 本 tick 结束时已连接；bit2–3 = 本 tick 应答数（封顶 3）；
/// bit4–7 = 发送目标编号（封顶 15，编号见 target 行）。
public enum SessionTickCode {
    public static func make(sent: Bool, connected: Bool, responses: Int, targetID: Int) -> Int {
        (sent ? 1 : 0)
            | (connected ? 2 : 0)
            | (min(max(responses, 0), 3) << 2)
            | (min(max(targetID, 0), 15) << 4)
    }

    public static func sent(_ code: Int) -> Bool { code & 0b0001 != 0 }
    public static func connected(_ code: Int) -> Bool { code & 0b0010 != 0 }
    public static func responses(_ code: Int) -> Int { (code >> 2) & 0b0011 }
    public static func targetID(_ code: Int) -> Int { (code >> 4) & 0b1111 }
}

// MARK: 记录内容类型

/// 1Hz 统计采样。可选字段为 nil 时在文件里写 null（该协议 / 该时刻拿不到）。
public struct SessionSample: Sendable, Equatable {
    public var lossPercent: Double
    public var txCount: UInt64
    public var rxCount: UInt64
    public var batteryVolts: Float
    public var rioCPUPercent: Float?
    /// 0–100 百分数。缺测写 null，真实零值写 0。
    public var canUtilizationPercent: Float?
    public var macCPUPercent: Double?
    public var macMemoryMB: Double?
    /// 机器人连续未喂狗（机器人侧看门狗）
    public var robotWatchdogNotFed: Bool
    public var brownout: Bool
    public var radioReachable: Bool
    public var hasRobotCode: Bool

    public init(lossPercent: Double, txCount: UInt64, rxCount: UInt64, batteryVolts: Float,
                rioCPUPercent: Float? = nil, canUtilizationPercent: Float? = nil,
                macCPUPercent: Double? = nil, macMemoryMB: Double? = nil,
                robotWatchdogNotFed: Bool = false, brownout: Bool = false,
                radioReachable: Bool = false, hasRobotCode: Bool = false) {
        self.lossPercent = lossPercent
        self.txCount = txCount
        self.rxCount = rxCount
        self.batteryVolts = batteryVolts
        self.rioCPUPercent = rioCPUPercent
        self.canUtilizationPercent = canUtilizationPercent
        self.macCPUPercent = macCPUPercent
        self.macMemoryMB = macMemoryMB
        self.robotWatchdogNotFed = robotWatchdogNotFed
        self.brownout = brownout
        self.radioReachable = radioReachable
        self.hasRobotCode = hasRobotCode
    }

    public func line(t: Double, dsEnabled: Bool, connected: Bool) -> String {
        var line = JSONLine()
        line.string("type", "sample")
        line.double("t", t)
        line.bool("connected", connected)
        line.bool("dsEnabled", dsEnabled)
        line.double("loss", lossPercent, decimals: 1)
        line.int("tx", Int(clamping: txCount))
        line.int("rx", Int(clamping: rxCount))
        line.double("battery", Double(batteryVolts), decimals: 2)
        line.double("rioCPU", Double(rioCPUPercent ?? 0), decimals: 1, isNil: rioCPUPercent == nil)
        line.double("can", Double(canUtilizationPercent ?? 0), decimals: 1, isNil: canUtilizationPercent == nil)
        line.double("macCPU", macCPUPercent ?? 0, decimals: 1, isNil: macCPUPercent == nil)
        line.double("macMemoryMB", macMemoryMB ?? 0, decimals: 1, isNil: macMemoryMB == nil)
        line.bool("robotCode", hasRobotCode)
        line.bool("watchdogNotFed", robotWatchdogNotFed)
        line.bool("brownout", brownout)
        line.bool("radio", radioReachable)
        return line.line
    }
}

/// 一次使能开始时的运行环境。不含主机名、用户名、文件路径等可定位到个人的信息；
/// 队伍号与机器人地址按用户决定保留（ADR-0011），用于对应到具体队伍跟进。
public struct SessionManifest: Sendable, Equatable {
    public var appVersion = ""
    public var build = ""
    public var osVersion = ""
    public var architecture = ""
    public var cpuCores = 0
    public var memoryGB = 0
    public var language = ""
    public var protocolKind = ""
    public var simulator = false
    public var teamNumber = 0
    public var manualIP = ""
    public var candidates: [String] = []
    public var connectedHost = ""
    public var mode = ""
    public var alliance = ""
    public var practice = false
    public var controlPeriodMS = 20
    public var silenceLimitMS = 1250
    public var heartbeatLimitMS = 200

    public init() {}

    func beginLine(id: String, startedAtMS: Int, connectedBeforeMS: Int) -> String {
        var line = JSONLine()
        line.string("type", "begin")
        line.int("format", SessionLogFormat.formatVersion)
        line.string("id", id)
        line.int("startedAt", startedAtMS)
        line.string("appVersion", appVersion)
        line.string("build", build)
        line.string("osVersion", osVersion)
        line.string("architecture", architecture)
        line.int("cpuCores", cpuCores)
        line.int("memoryGB", memoryGB)
        line.string("language", language)
        line.string("protocol", protocolKind)
        line.bool("simulator", simulator)
        line.int("team", teamNumber)
        line.string("manualIP", manualIP)
        line.strings("candidates", candidates)
        line.string("connectedHost", connectedHost)
        line.string("mode", mode)
        line.string("alliance", alliance)
        line.bool("practice", practice)
        line.int("controlPeriodMs", controlPeriodMS)
        line.int("silenceLimitMs", silenceLimitMS)
        line.int("heartbeatLimitMs", heartbeatLimitMS)
        line.int("connectedBeforeMs", connectedBeforeMS)
        return line.line
    }
}

/// 使能结束的原因。uncleanExit 只由下次启动时的补标记产生（本次运行没写 end 行）。
public enum SessionEndReason: String, Sendable, CaseIterable {
    case operatorDisable
    case practiceDisable
    case autoDisable
    case watchdog
    case estop
    case appQuit
    case uncleanExit
}

/// 类型化标记（mark 行的 kind）；linkUp / linkDown 由记录器按链路状态自己写。
public enum SessionMark: String, Sendable, CaseIterable {
    case uiStall
    case estop
    case sleep
    case wake
}

/// 汇总指标：接收端只看这一小段就能贴标签，不必解析整份时序。全部是「使能期间」的统计，
/// reconnectMs 除外（失能之后）。-1 / false = 不适用或未发生。
public struct SessionSummary: Sendable, Equatable {
    public var enabledMS = 0
    public var enabledTicks = 0
    public var enabledResponses = 0
    /// 使能期间没发出控制包的 tick 数
    public var sendFailures = 0
    /// 使能期间相邻 tick 间隔超过阈值的次数（控制环节拍中断）
    public var tickGaps = 0
    public var maxTickGapMS = 0
    /// 使能期间墙钟跳变（睡眠 / 系统对时）次数
    public var wallGaps = 0
    /// 使能期间链路从「已连接」变成「未连接」的次数
    public var linkLostWhileEnabled = 0
    /// 首次断链发生在使能后第几毫秒；-1 = 使能期间未断
    public var firstLinkLostAtMS = -1
    /// 使能期间 UI 心跳看门狗触发次数与最长一次冻结
    public var uiStalls = 0
    public var maxUIStallMS = 0
    public var maxLossPercent: Double = 0
    /// 丢包超过 SessionLogFormat.highLossPercent 的采样秒数
    public var highLossSeconds = 0
    public var robotWatchdogNotFedSeconds = 0
    public var brownoutSeconds = 0
    public var estop = false
    /// 失能时链路已断：到重新连上用了几毫秒；-1 = 尾段内没连上，或失能时链路没断
    public var reconnectMS = -1
    public var uncleanExit = false

    public init() {}

    var json: String {
        var line = JSONLine()
        line.int("enabledMs", enabledMS)
        line.int("enabledTicks", enabledTicks)
        line.int("enabledResponses", enabledResponses)
        line.int("sendFailures", sendFailures)
        line.int("tickGaps", tickGaps)
        line.int("maxTickGapMs", maxTickGapMS)
        line.int("wallGaps", wallGaps)
        line.int("linkLostWhileEnabled", linkLostWhileEnabled)
        line.int("firstLinkLostAtMs", firstLinkLostAtMS)
        line.int("uiStalls", uiStalls)
        line.int("maxUiStallMs", maxUIStallMS)
        line.double("maxLossPercent", maxLossPercent, decimals: 1)
        line.int("highLossSeconds", highLossSeconds)
        line.int("robotWatchdogNotFedSeconds", robotWatchdogNotFedSeconds)
        line.int("brownoutSeconds", brownoutSeconds)
        line.bool("estop", estop)
        line.int("reconnectMs", reconnectMS)
        line.bool("uncleanExit", uncleanExit)
        return line.line
    }

    /// 异常退出补标记里的 summary：其余指标未知，不写。
    static let uncleanJSON = "{\"uncleanExit\":true}"
}

// MARK: JSON 构造（定序键；不依赖 JSONSerialization 的字典序，也不吃 locale）

public struct JSONLine {
    private var body = ""
    private var count = 0

    public var line: String { "{" + body + "}" }

    public init() {}

    public mutating func string(_ key: String, _ value: String) {
        prefix(key)
        body += JSONText.escaped(value)
    }

    public mutating func int(_ key: String, _ value: Int) {
        prefix(key)
        body += String(value)
    }

    public mutating func double(_ key: String, _ value: Double, decimals: Int = 3, isNil: Bool = false) {
        prefix(key)
        body += isNil ? "null" : JSONText.fixed(value, decimals: decimals)
    }

    public mutating func bool(_ key: String, _ value: Bool) {
        prefix(key)
        body += value ? "true" : "false"
    }

    public mutating func strings(_ key: String, _ values: [String]) {
        prefix(key)
        body += "[" + values.map { JSONText.escaped($0) }.joined(separator: ",") + "]"
    }

    /// 已是合法 JSON 的片段（嵌套对象 / 数组）
    public mutating func raw(_ key: String, _ json: String) {
        prefix(key)
        body += json
    }

    private mutating func prefix(_ key: String) {
        if count > 0 { body += "," }
        count += 1
        body += JSONText.escaped(key) + ":"
    }
}

public enum JSONText {
    /// RFC 8259 字符串：只转义引号、反斜杠与控制字符，其余 UTF-8 原样输出。
    public static func escaped(_ text: String) -> String {
        var out = "\""
        out.reserveCapacity(text.utf8.count + 2)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    var hex = String(scalar.value, radix: 16, uppercase: true)
                    while hex.count < 4 { hex = "0" + hex }
                    out += "\\u" + hex
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// 定点小数（与 locale 无关）：非有限值输出 null，-0 归 0。
    public static func fixed(_ value: Double, decimals: Int) -> String {
        guard value.isFinite else { return "null" }
        let scale = Int64(pow(10, Double(decimals)))
        var scaled = (value * Double(scale)).rounded()
        let negative = scaled < 0
        if negative { scaled = -scaled }
        let units = Int64(scaled)
        let whole = String(units / scale)
        guard decimals > 0 else { return negative ? "-" + whole : whole }
        var fraction = String(units % scale)
        while fraction.count < decimals { fraction = "0" + fraction }
        return (negative ? "-" : "") + whole + "." + fraction
    }
}

// MARK: 读取（回归验证与人工检查用）

public enum SessionLogReader {
    /// 逐行解析成字典。空行跳过；坏行给空字典占位——异常退出会留下半行，接收端必须容忍。
    public static func lines(in data: Data) -> [[String: Any]] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map { piece in
            guard let object = try? JSONSerialization.jsonObject(with: Data(piece.utf8)),
                  let dictionary = object as? [String: Any] else { return [:] }
            return dictionary
        }
    }

    public static func lines(in url: URL) throws -> [[String: Any]] {
        try lines(in: Data(contentsOf: url))
    }

    /// 最后一个非空行是否为 end 行（= 这份记录正常收尾）
    public static func hasEndLine(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8),
              let last = text.split(separator: "\n", omittingEmptySubsequences: true).last else { return false }
        return last.hasPrefix("{\"type\":\"end\"")
    }
}

// MARK: 目录维护（启动时在记录队列上执行一次）

public enum SessionLogMaintenance {
    private struct Entry {
        var url: URL
        var modified: Date
        var size: Int64
    }

    /// 上次运行没写完的记录（缺 end 行）补一条「异常退出」。返回补过的文件，按修改时间升序。
    /// 刚改动不到 uncleanExitMinimumAge 的文件不碰：可能是并行会话正在写。
    public static func markUncleanExits(in directory: URL, now: Date = Date()) -> [URL] {
        var marked: [URL] = []
        for entry in entries(in: directory)
        where now.timeIntervalSince(entry.modified) >= SessionLogFormat.uncleanExitMinimumAge {
            guard let data = try? Data(contentsOf: entry.url), !SessionLogReader.hasEndLine(data) else { continue }
            var line = JSONLine()
            line.string("type", "end")
            line.string("reason", SessionEndReason.uncleanExit.rawValue)
            line.int("detectedAt", milliseconds(now))
            line.string("detail", "no end line found at next launch")
            line.raw("summary", SessionSummary.uncleanJSON)
            // 半行（崩溃时写到一半）先补换行，end 行才能独立成行
            let separator = (data.last == UInt8(ascii: "\n") || data.isEmpty) ? "" : "\n"
            guard let text = (separator + line.line + "\n").data(using: .utf8), append(text, to: entry.url) else { continue }
            marked.append(entry.url)
        }
        return marked
    }

    /// 本地保留：超过 olderThan 的删除；总量超过 maxBytes 时从最旧的删起。返回删除数。
    public static func prune(in directory: URL, now: Date = Date(),
                             olderThan: TimeInterval = SessionLogFormat.retentionDays,
                             maxBytes: Int64 = SessionLogFormat.retentionBytes) -> Int {
        let fileManager = FileManager.default
        var removed = 0
        var remaining = entries(in: directory).filter { entry in
            guard now.timeIntervalSince(entry.modified) > olderThan else { return true }
            guard (try? fileManager.removeItem(at: entry.url)) != nil else { return true }
            removed += 1
            return false
        }
        var total = remaining.reduce(0) { $0 + $1.size }
        while total > maxBytes, !remaining.isEmpty {
            let oldest = remaining.removeFirst()
            guard (try? fileManager.removeItem(at: oldest.url)) != nil else { break }
            total -= oldest.size
            removed += 1
        }
        return removed
    }

    /// 目录下的记录文件（仅普通文件；符号链接一律跳过——不读、不写、不删），按修改时间升序。
    private static func entries(in directory: URL) -> [Entry] {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants]
        ) else { return [] }
        var out: [Entry] = []
        for url in urls where url.pathExtension == SessionLogFormat.fileExtension {
            // attributesOfItem 不跟随符号链接：链接本身会以 .typeSymbolicLink 出现
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date else { continue }
            out.append(Entry(url: url, modified: modified,
                             size: (attributes[.size] as? NSNumber)?.int64Value ?? 0))
        }
        return out.sorted { ($0.modified, $0.url.path) < ($1.modified, $1.url.path) }
    }

    private static func append(_ data: Data, to url: URL) -> Bool {
        guard let handle = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        do {
            try handle.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    static func milliseconds(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded())
    }
}
