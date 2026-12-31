// DSCoreRoomBenchEvidence — 读编排器自己写下的几份证据文件（离线重算 reanalyze 用）。
//
// 证据文件是外部输入：字段缺失、类型不对、几份文件彼此对不上，都不能让复核崩溃（#374），也不能悄悄跳过。
// 这里的每个读取函数只做两件事：严格取值（EvidenceValue），把读到的东西原样交回，并把不对劲的地方列成 EvidenceProblem。
// 问题怎么处置（明确失败、记未验证、还是停止分析）由调用方决定，见 DSCoreRoomBench 的 loadEvidence。
import Foundation

/// 严格取 JSON 里的标量。不走 NSNumber 的宽松桥接：各平台的桥接规则不一样（布尔能当数字用），而一份证据该不该被认，三端必须一个口径。
/// JSONSerialization 解析出来的数字，整数是 q / i / s / l / Q 这些类型码，小数是 d / f，布尔是 c。
public enum EvidenceValue {
    @inline(__always)
    private static func singleTypeByte(_ number: NSNumber) -> CChar? {
        let ptr = number.objCType
        let first = ptr[0]
        guard first != 0, ptr[1] == 0 else { return nil }
        return first
    }

    /// 只认 JSON 的 true / false。
    public static func flag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, !(value is String), singleTypeByte(number) == 0x63 /* 'c' */ else { return nil }
        return number.boolValue
    }

    /// 不带小数点、不带指数、不是负数的整数。布尔、字符串、小数、负数、超出 64 位的都不认。
    public static func unsignedInteger(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, !(value is String), let code = singleTypeByte(number) else { return nil }
        switch code {
        case 0x71 /* 'q' */, 0x69 /* 'i' */, 0x73 /* 's' */, 0x6C /* 'l' */:
            let v = number.int64Value
            guard v >= 0 else { return nil }
            return UInt64(v)
        case 0x51 /* 'Q' */, 0x49 /* 'I' */, 0x53 /* 'S' */, 0x4C /* 'L' */:
            return number.uint64Value
        default:
            return nil
        }
    }

    /// 时间戳：系统单调时钟的纳秒读数。非负整数，而且小于 2^63（离这个上限还有几百年）——承重的相减都落在有符号 64 位里。
    public static func timestamp(_ value: Any?) -> UInt64? {
        guard let integer = unsignedInteger(value), integer < UInt64(1) << 63 else { return nil }
        return integer
    }

    /// 有限的正数（合格上限这一类量）。布尔、字符串、零、负数、无穷大都不认。
    public static func positiveNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, !(value is String), singleTypeByte(number) != 0x63 /* 'c' */ else { return nil }
        let v = number.doubleValue
        guard v.isFinite, v > 0 else { return nil }
        return v
    }

    /// 有限的非负数（记下的毫秒数这一类量）。布尔、字符串、负数、无穷大都不认。
    public static func nonNegativeNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, !(value is String), singleTypeByte(number) != 0x63 /* 'c' */ else { return nil }
        let v = number.doubleValue
        guard v.isFinite, v >= 0 else { return nil }
        return v
    }

    public static func text(_ value: Any?) -> String? { value as? String }
    public static func object(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    public static func array(_ value: Any?) -> [Any]? { value as? [Any] }
    public static func isNull(_ value: Any?) -> Bool { value is NSNull }

    /// 写给人看的「读到了什么」。
    public static func describe(_ value: Any?) -> String {
        if isNull(value) { return "null" }
        if value == nil { return "没有这一项" }
        if let text = value as? String { return "字符串「\(text)」" }
        if let number = value as? NSNumber { return singleTypeByte(number) == 0x63 ? "布尔值 \(number)" : "数字 \(number)" }
        if value is [Any] { return "数组" }
        if value is [String: Any] { return "对象" }
        return "别的类型"
    }

    /// 把一份文件的全文解析成 JSON 对象；解析不了、或者顶层不是对象，返回 nil。
    static func parseObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return object as? [String: Any]
    }
}

// MARK: - 问题

public struct EvidenceProblem: Equatable, Sendable {
    public enum Severity: Equatable, Sendable {
        /// 证据缺损或自相矛盾：这一条明确判失败。
        case damaged
        /// 该有的信息定不下来（比如某个进程的结束时刻没记全）：依赖它的断言记未验证。
        case unknown
    }

    public var severity: Severity
    public var file: String
    /// 被违反的那条要求的名字。同一份文件同一条要求的几处问题并成一条报出来。
    public var rule: String
    /// 给人读的说明：哪一行、哪一条、哪个字段、读到了什么。
    public var detail: String

    public init(_ severity: Severity, file: String, rule: String, detail: String) {
        self.severity = severity
        self.file = file
        self.rule = rule
        self.detail = detail
    }

    public static func damaged(_ file: String, _ rule: String, _ detail: String) -> EvidenceProblem {
        EvidenceProblem(.damaged, file: file, rule: rule, detail: detail)
    }

    public static func unknown(_ file: String, _ rule: String, _ detail: String) -> EvidenceProblem {
        EvidenceProblem(.unknown, file: file, rule: rule, detail: detail)
    }
}

// MARK: - 各份文件的读取

public enum EvidenceFiles {
    /// 驱动会拉起的四个实例。
    public static let instances = ["H", "A", "B", "C"]
    /// 一段时长的合法上限。产品只接受 1–999 秒的整数。
    public static let maxDurationSeconds: UInt64 = 999
    /// 停机时延合格上限的合理上限（1 小时）。比它还大的数只可能是坏了的证据。
    public static let maxLimitMilliseconds: Double = 3_600_000

    private static let completeRound = "每一行都是完整的局次记录"
    private static let armedRule = "tArmed 里有每个参赛实例的武装时刻，在开赛命令之后、统一开赛时刻之前"

    // MARK: rounds.jsonl

    /// 一局的记录（rounds.jsonl 的一行）。
    public struct Round: Equatable, Sendable {
        public var label: String
        public var item: String
        public var participants: [String]
        public var auto: Int
        public var transition: Int
        public var teleop: Int
        /// 编排器发出开赛命令的时刻。
        public var startCommand: UInt64
        /// 统一开赛时刻（房主权威时间线）。读不出来时为 nil：迟到量不重算，别的不受影响。
        public var startAt: UInt64?
        /// 编排器观察到各个参赛实例已武装的时刻（tArmed，实例名 → 时刻）。「之后到下一次武装之前不该有使能包」的窗口以它为终点（#373）。
        /// 更早的证据没有这一项，或是空的：窗口终点退而取下一局开赛命令的时刻。
        public var armed: [String: UInt64]

        public init(label: String, item: String, participants: [String], auto: Int, transition: Int, teleop: Int, startCommand: UInt64, startAt: UInt64?,
                    armed: [String: UInt64] = [:]) {
            self.label = label
            self.item = item
            self.participants = participants
            self.auto = auto
            self.transition = transition
            self.teleop = teleop
            self.startCommand = startCommand
            self.startAt = startAt
            self.armed = armed
        }
    }

    public struct RoundLines: Equatable, Sendable {
        public var rounds: [Round] = []
        public var problems: [EvidenceProblem] = []
        /// 读不出来、没有产出局次的行数。
        public var rejectedLines = 0
    }

    /// rounds.jsonl 的各行（空行跳过，行号按原文件数）。必需字段读不出来的行不产出局次，记一条 damaged 问题；
    /// 可选字段（统一开赛时刻）读不出来只记问题，局次照常产出。
    public static func rounds(lines: [String]) -> RoundLines {
        var result = RoundLines()
        var seen: [String: Int] = [:]
        var armedMentioned = false
        var roundsWithoutArmed: [(number: Int, label: String)] = []
        for (index, line) in lines.enumerated() {
            let number = index + 1
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            func reject(_ detail: String) {
                result.problems.append(.damaged("rounds.jsonl", completeRound, "第 \(number) 行\(detail)"))
                result.rejectedLines += 1
            }
            guard let object = EvidenceValue.parseObject(line) else {
                reject("不是合法的 JSON 对象")
                continue
            }
            armedMentioned = armedMentioned || object["tArmed"] != nil
            func absent(_ key: String, _ expectation: String) -> Bool {
                guard object[key] == nil else { return false }
                reject("没有 \(key)（应为\(expectation)）")
                return true
            }
            guard !absent("label", "非空字符串"), !absent("participants", "由实例名组成的非空数组"),
                  !absent("auto", "1–999 的整数"), !absent("transition", "1–999 的整数"), !absent("teleop", "1–999 的整数"),
                  !absent("tStartCommand", "非负整数时间戳") else { continue }
            guard let label = EvidenceValue.text(object["label"]), !label.isEmpty else {
                reject("的 label 不是非空字符串（读到 \(EvidenceValue.describe(object["label"]))）")
                continue
            }
            let listed = EvidenceValue.array(object["participants"])
            let participants = listed?.compactMap(EvidenceValue.text) ?? []
            guard let listed, !listed.isEmpty, participants.count == listed.count, Set(participants).count == participants.count,
                  participants.allSatisfy({ instances.contains($0) }) else {
                let shown = listed.map { "[" + $0.map(EvidenceValue.describe).joined(separator: ", ") + "]" } ?? EvidenceValue.describe(object["participants"])
                reject("（\(label)）的 participants 不是由 H / A / B / C 组成、不重复的非空数组（读到 \(shown)）")
                continue
            }
            var fault: String?
            func duration(_ key: String) -> UInt64? {
                if let seconds = EvidenceValue.unsignedInteger(object[key]), (1...maxDurationSeconds).contains(seconds) { return seconds }
                if fault == nil { fault = "（\(label)）的 \(key) 不是 1–999 的整数（读到 \(EvidenceValue.describe(object[key]))）" }
                return nil
            }
            let auto = duration("auto"), transition = duration("transition"), teleop = duration("teleop")
            guard fault == nil, let auto, let transition, let teleop, let command = EvidenceValue.timestamp(object["tStartCommand"]) else {
                reject(fault ?? "（\(label)）的 tStartCommand 不是非负整数时间戳（读到 \(EvidenceValue.describe(object["tStartCommand"]))）")
                continue
            }
            var startAt: UInt64?
            if object["tStartAt"] != nil {
                if let at = EvidenceValue.timestamp(object["tStartAt"]) {
                    startAt = at
                } else {
                    result.problems.append(.damaged("rounds.jsonl", "统一开赛时刻是合法的时间戳",
                                                    "第 \(number) 行（\(label)）的 tStartAt 不是非负整数时间戳（读到 \(EvidenceValue.describe(object["tStartAt"]))），这一局的迟到量不重算"))
                }
            }
            if let at = startAt, at <= command {
                result.problems.append(.damaged("rounds.jsonl", "统一开赛时刻晚于开赛命令", "第 \(number) 行（\(label)）：tStartAt \(at) 不晚于 tStartCommand \(command)"))
                startAt = nil
            }
            // 武装时刻（#373）：有这一项就得对得上——只列参赛实例、每个参赛实例都有、时刻在开赛命令之后、统一开赛时刻之前。
            // 不对的条目不采信。更早的证据整个没有这一项，不算问题（窗口终点退而取开赛命令的时刻，依据写明）
            var armed: [String: UInt64] = [:]
            if object["tArmed"] != nil {
                if let listed = EvidenceValue.object(object["tArmed"]) {
                    let foreign = listed.keys.filter { !participants.contains($0) }.sorted()
                    if !foreign.isEmpty {
                        result.problems.append(.damaged("rounds.jsonl", armedRule,
                                                        "第 \(number) 行（\(label)）的 tArmed 里有不是参赛实例的：\(foreign.joined(separator: "、"))"))
                    }
                    var faults: [String] = []
                    for identifier in participants {
                        if let at = EvidenceValue.timestamp(listed[identifier]), at > command, startAt.map({ at < $0 }) ?? true {
                            armed[identifier] = at
                        } else {
                            faults.append("\(identifier) 读到 \(EvidenceValue.describe(listed[identifier]))")
                        }
                    }
                    if !faults.isEmpty {
                        result.problems.append(.damaged("rounds.jsonl", armedRule,
                                                        "第 \(number) 行（\(label)）的 tArmed 里\(faults.joined(separator: "，"))，应在开赛命令 \(command) 之后、统一开赛时刻之前"))
                    }
                } else {
                    result.problems.append(.damaged("rounds.jsonl", "tArmed 是「实例名 → 武装时刻」",
                                                    "第 \(number) 行（\(label)）的 tArmed 读到 \(EvidenceValue.describe(object["tArmed"]))"))
                }
            } else {
                roundsWithoutArmed.append((number, label))
            }
            if let first = seen[label] {
                result.problems.append(.damaged("rounds.jsonl", "标签不重复", "第 \(number) 行的标签 \(label) 与第 \(first) 行重复"))
            } else {
                seen[label] = number
            }
            result.rounds.append(Round(label: label, item: EvidenceValue.text(object["item"]) ?? "", participants: participants,
                                       auto: Int(auto), transition: Int(transition), teleop: Int(teleop), startCommand: command, startAt: startAt,
                                       armed: armed))
        }
        // 记武装时刻的驱动每一局都写这一项：别的局有、这一局没有，就是证据不全
        if armedMentioned, !roundsWithoutArmed.isEmpty {
            let whereText = roundsWithoutArmed.map { "第 \($0.number) 行（\($0.label)）" }.joined(separator: "、")
            result.problems.append(.damaged("rounds.jsonl", "每一局都记了武装时刻", "没有 tArmed：\(whereText)"))
        }
        return result
    }

    // MARK: sync-deviation.json

    public struct RoundEnding: Equatable, Sendable {
        public var endedAt: UInt64
        public var completesNaturally: Bool

        public init(endedAt: UInt64, completesNaturally: Bool) {
            self.endedAt = endedAt
            self.completesNaturally = completesNaturally
        }
    }

    public struct Endings: Equatable, Sendable {
        public var endings: [String: RoundEnding] = [:]
        public var problems: [EvidenceProblem] = []
        /// 结束时刻读不读得出来。文件不存在、不是带 perRound 数组的 JSON 对象都是 false。
        public var usable = false
    }

    private static let completeEnding = "perRound 的每一条都读得出标签、结束时刻与是否自然跑完"

    /// sync-deviation.json 的 perRound：每局的结束时刻与是否自然跑完。
    public static func endings(text: String?) -> Endings {
        var result = Endings()
        guard let text else { return result }
        guard let object = EvidenceValue.parseObject(text), let entries = EvidenceValue.array(object["perRound"]) else {
            result.problems.append(.damaged("sync-deviation.json", "是带 perRound 数组的 JSON 对象", "解析不出来"))
            return result
        }
        result.usable = true
        for (index, value) in entries.enumerated() {
            let position = "第 \(index + 1) 条"
            guard let entry = EvidenceValue.object(value) else {
                result.problems.append(.damaged("sync-deviation.json", completeEnding, "\(position)不是 JSON 对象"))
                continue
            }
            // 必需字段逐个取值；说明里只列不对的那几个，各自写着读到了什么
            let label = EvidenceValue.text(entry["label"]).flatMap { $0.isEmpty ? nil : $0 }
            let endedAt = EvidenceValue.timestamp(entry["tEnd"])
            let natural = EvidenceValue.flag(entry["completesNaturally"])
            guard let label, let endedAt, let natural else {
                func wrong(_ name: String, _ value: Any?) -> String? { value == nil ? "\(name) \(EvidenceValue.describe(entry[name]))" : nil }
                let faults = [wrong("label", label), wrong("tEnd", endedAt), wrong("completesNaturally", natural)].compactMap { $0 }
                result.problems.append(.damaged("sync-deviation.json", completeEnding, "\(position)：\(faults.joined(separator: "，"))"))
                continue
            }
            if result.endings[label] != nil {
                result.problems.append(.damaged("sync-deviation.json", "perRound 里标签不重复", "\(position)的标签 \(label) 重复"))
            }
            result.endings[label] = RoundEnding(endedAt: endedAt, completesNaturally: natural)
        }
        return result
    }

    // MARK: cleanup.json

    /// cleanup.json 里各实例历次进程的记录。
    public struct Launches: Equatable, Sendable {
        /// 每个实例历次进程的证据目录名（只取路径的最后一段：证据目录会被搬走，绝对路径不可信）。
        public var directories: [String: [String]] = [:]
        /// 每个实例历次进程的结束时刻，与 directories 一一对应；没记下的是 nil。
        public var ends: [String: [UInt64?]] = [:]
        public var beganAt: UInt64?
        /// 收尾结束的时刻（cleanup.json 的 endedAt）。到这时所有进程都已退出，之后不可能再有控制包。
        public var endedAt: UInt64?
        /// 场景进行中就退出的进程（「实例#第几次」）。
        public var exitedInScenario: Set<String> = []
        /// 文件里有没有 launchEnds。更早的驱动不写这一项，那时还活着的进程以收尾开始那一刻为界。
        public var recordsEnds = false
        /// 结束时刻读不出来的实例。与证据目录对不对得上由 reconcileLaunches 另查。
        public var unreadableEnds: Set<String> = []
        /// 文件在，但整个读不出来。
        public var unreadable = false

        public init() {}
    }

    private static let directoriesRule = "launchDirectories 是「实例名 → 证据目录路径数组」"
    private static let endsRule = "launchEnds 是「实例名 → 结束时刻数组」"

    public static func launches(cleanupText text: String?) -> (launches: Launches, problems: [EvidenceProblem]) {
        var launches = Launches()
        var problems: [EvidenceProblem] = []
        guard let text else { return (launches, problems) }
        guard let object = EvidenceValue.parseObject(text) else {
            problems.append(.damaged("cleanup.json", "是合法的 JSON 对象", "解析不出来"))
            launches.unreadable = true
            return (launches, problems)
        }
        if object["launchDirectories"] != nil {
            if let listed = EvidenceValue.object(object["launchDirectories"]) {
                for identifier in listed.keys.sorted() {
                    let paths = EvidenceValue.array(listed[identifier])
                    let names = paths?.compactMap { path -> String? in
                        guard let path = EvidenceValue.text(path), !path.isEmpty else { return nil }
                        return (path as NSString).lastPathComponent
                    }
                    guard instances.contains(identifier), let paths, let names, names.count == paths.count else {
                        let why = instances.contains(identifier) ? "不是非空字符串组成的数组" : "不认识的实例"
                        problems.append(.damaged("cleanup.json", directoriesRule, "\(identifier)：\(why)（读到 \(EvidenceValue.describe(listed[identifier]))）"))
                        continue
                    }
                    launches.directories[identifier] = names
                }
            } else {
                problems.append(.damaged("cleanup.json", directoriesRule, "读到 \(EvidenceValue.describe(object["launchDirectories"]))"))
            }
        }
        if object["launchEnds"] != nil {
            launches.recordsEnds = true
            if let listed = EvidenceValue.object(object["launchEnds"]) {
                for identifier in listed.keys.sorted() {
                    guard instances.contains(identifier) else {
                        problems.append(.damaged("cleanup.json", endsRule, "不认识的实例 \(identifier)（读到 \(EvidenceValue.describe(listed[identifier]))）"))
                        continue
                    }
                    guard let values = EvidenceValue.array(listed[identifier]) else {
                        problems.append(.damaged("cleanup.json", endsRule, "\(identifier) 不是数组（读到 \(EvidenceValue.describe(listed[identifier]))）"))
                        launches.unreadableEnds.insert(identifier)
                        continue
                    }
                    var ends: [UInt64?] = []
                    for (index, value) in values.enumerated() {
                        // null = 这次进程的结束时刻没记下。驱动只在自己没经退出路径就死掉的进程上留 null：那一轮的收尾检查本来就不通过
                        if EvidenceValue.isNull(value) {
                            ends.append(nil)
                            problems.append(.unknown("cleanup.json", "launchEnds 的每一项都记下了结束时刻", "\(identifier) 第 \(index + 1) 项是 null：这次进程的结束时刻没记下"))
                            continue
                        }
                        guard let ended = EvidenceValue.timestamp(value) else {
                            // 读不出来的那一项照样占一位（留 nil），结束时刻数组与进程次数始终一一对应
                            ends.append(nil)
                            problems.append(.unknown("cleanup.json", "launchEnds 的每一项是结束时刻或 null",
                                                     "\(identifier) 第 \(index + 1) 项不是非负整数时间戳（读到 \(EvidenceValue.describe(value))）"))
                            continue
                        }
                        ends.append(ended)
                    }
                    launches.ends[identifier] = ends
                    if ends.contains(where: { $0 == nil }) { launches.unreadableEnds.insert(identifier) }
                }
            } else {
                problems.append(.damaged("cleanup.json", endsRule, "读到 \(EvidenceValue.describe(object["launchEnds"]))"))
                launches.unreadableEnds.formUnion(instances)
            }
        }
        // 收尾开始、收尾结束、各进程的退出记录：写出 cleanup.json 的每一版驱动都记，缺了就是证据不全
        if let began = EvidenceValue.timestamp(object["beganAt"]) {
            launches.beganAt = began
        } else {
            problems.append(.damaged("cleanup.json", "beganAt 是非负整数时间戳", "读到 \(EvidenceValue.describe(object["beganAt"]))"))
        }
        if let ended = EvidenceValue.timestamp(object["endedAt"]) {
            launches.endedAt = ended
            if let began = launches.beganAt, ended < began {
                problems.append(.damaged("cleanup.json", "收尾结束时刻不早于收尾开始时刻", "endedAt \(ended) 早于 beganAt \(began)"))
            }
        } else {
            problems.append(.damaged("cleanup.json", "endedAt 是非负整数时间戳", "读到 \(EvidenceValue.describe(object["endedAt"]))"))
        }
        if let exits = EvidenceValue.object(object["exits"]) {
            for (key, value) in exits.sorted(by: { $0.key < $1.key }) {
                guard let entry = EvidenceValue.object(value) else {
                    problems.append(.damaged("cleanup.json", "exits 的每一项是对象", "\(key)：读到 \(EvidenceValue.describe(value))"))
                    continue
                }
                if EvidenceValue.flag(entry["exitedDuringScenario"]) == true { launches.exitedInScenario.insert(key) }
            }
        } else {
            problems.append(.damaged("cleanup.json", "exits 是对象", "读到 \(EvidenceValue.describe(object["exits"]))"))
        }
        return (launches, problems)
    }

    /// 记下的结束时刻要和证据目录对得上：每个有目录的实例，launchEnds 里都得有一项，长度相等。
    /// 对不上的实例记 unknown 问题并列为读不出来（#374：数组过短时原先直接越界崩溃）。
    public static func reconcileLaunches(_ launches: inout Launches, directories: [String: [String]]) -> [EvidenceProblem] {
        var problems: [EvidenceProblem] = []
        guard launches.recordsEnds, !launches.unreadable else { return problems }
        for identifier in instances.sorted() {
            guard let count = directories[identifier]?.count, count > 0, !launches.unreadableEnds.contains(identifier) else { continue }
            let recorded = launches.ends[identifier]?.count
            if recorded != count {
                let shown = launches.ends[identifier] == nil ? "没有这一项" : "只有 \(recorded ?? 0) 项"
                problems.append(.unknown("cleanup.json", "launchEnds 与 launchDirectories 一一对应",
                                         "\(identifier) 有 \(count) 个证据目录，launchEnds.\(identifier) \(shown)"))
                launches.unreadableEnds.insert(identifier)
            }
        }
        return problems
    }

    // MARK: zero-enable-windows.json

    /// 联测时登记的一条「这段时间里不该有使能包」断言。
    public struct ZeroEnableRecord: Equatable, Sendable {
        public var label: String
        public var item: String
        public var what: String
        public var instance: String
        /// start（整局）、firstDisable（首个失能包之后）或 armed（武装之后到统一开赛之前的倒数段）。
        public var after: String

        public init(label: String, item: String, what: String, instance: String, after: String) {
            self.label = label
            self.item = item
            self.what = what
            self.instance = instance
            self.after = after
        }
    }

    private static let completeWindow = "windows 的每一条都读得出局次、实例与起算点"

    /// zero-enable-windows.json：联测时登记过的「这段时间里不该有使能包」断言。entries 是文件里 windows 数组的条数（读不出来的那些也算）。
    public static func zeroEnableWindows(text: String?) -> (windows: [ZeroEnableRecord], entries: Int, problems: [EvidenceProblem]) {
        var windows: [ZeroEnableRecord] = []
        var problems: [EvidenceProblem] = []
        guard let text else { return (windows, 0, problems) }
        guard let object = EvidenceValue.parseObject(text), let entries = EvidenceValue.array(object["windows"]) else {
            problems.append(.damaged("zero-enable-windows.json", "是带 windows 数组的 JSON 对象", "解析不出来"))
            return (windows, 0, problems)
        }
        for (index, value) in entries.enumerated() {
            let position = "第 \(index + 1) 条"
            guard let entry = EvidenceValue.object(value) else {
                problems.append(.damaged("zero-enable-windows.json", completeWindow, "\(position)不是 JSON 对象"))
                continue
            }
            // 必需字段逐个取值；说明里只列不对的那几个，各自写着读到了什么
            let label = EvidenceValue.text(entry["label"]).flatMap { $0.isEmpty ? nil : $0 }
            let instance = EvidenceValue.text(entry["instance"]).flatMap { instances.contains($0) ? $0 : nil }
            let after = EvidenceValue.text(entry["after"]).flatMap { ["start", "firstDisable", "armed"].contains($0) ? $0 : nil }
            guard let label, let instance, let after else {
                func wrong(_ name: String, _ value: Any?) -> String? { value == nil ? "\(name) \(EvidenceValue.describe(entry[name]))" : nil }
                let faults = [wrong("label", label), wrong("instance", instance), wrong("after", after)].compactMap { $0 }
                problems.append(.damaged("zero-enable-windows.json", completeWindow,
                                         "\(position)：\(faults.joined(separator: "，"))（instance 应是 H / A / B / C 之一，after 应是 start、firstDisable 或 armed）"))
                continue
            }
            windows.append(ZeroEnableRecord(label: label, item: EvidenceValue.text(entry["item"]) ?? "", what: EvidenceValue.text(entry["what"]) ?? "",
                                            instance: instance, after: after))
        }
        return (windows, entries.count, problems)
    }

    /// 按起算点数条数（start / firstDisable / armed 各几条）。
    public static func zeroEnableKinds(_ windows: [ZeroEnableRecord]) -> [String: UInt64] {
        var kinds: [String: UInt64] = [:]
        for window in windows { kinds[window.after, default: 0] += 1 }
        return kinds
    }

    /// zero-enable-windows.json 作为一份登记清单，该对照的三样东西。
    public struct RegistryExpectations: Sendable {
        /// 联测计划里的一条：哪一局、哪个实例、从哪里起算。
        public struct Planned: Hashable, Sendable {
            public var label: String
            public var instance: String
            public var after: String
            public init(label: String, instance: String, after: String) {
                self.label = label
                self.instance = instance
                self.after = after
            }
        }

        /// 按局次记录该有的一条倒数段断言：哪一局、哪个实例。
        public struct Pair: Hashable, Sendable {
            public var label: String
            public var instance: String
            public init(label: String, instance: String) {
                self.label = label
                self.instance = instance
            }
        }

        /// summary.json 的 zeroEnableWindows（联测时登记了几条）。读不出来、或者摘要里没有这一项时为 nil：条数不比，其余照查。
        public var summaryCount: UInt64?
        /// summary.json 的 zeroEnableWindowKinds（各起算点几条）。更早的摘要没有这一项时为 nil。
        public var summaryKinds: [String: UInt64]?
        /// 按局次记录，每局每个参赛实例一条。
        public var countdown: [Pair] = []
        /// 局次记录里有的标签。
        public var roundLabels: Set<String> = []
        /// 联测计划：场景给哪一局、哪个实例登记哪一类断言。
        public var planned: [Planned] = []
        public init() {}
    }

    /// zero-enable-windows.json 作为一份登记清单齐不齐、对不对（#407）。
    /// 整条删掉的断言，剩下的逐条判都会通过，所以不能只看剩下的那些。拿清单对照三样它自己对不上的东西：
    /// summary.json 记的登记数（总数、按起算点分类的计数）、按局次记录该有的倒数段断言、联测计划里场景登记的断言。
    /// 返回的问题一律判失败：清单被动过、或者驱动写错了，都不是「这一条通过了」。
    public static func auditZeroEnableRegistry(_ windows: [ZeroEnableRecord], entries: Int, expectations: RegistryExpectations) -> [EvidenceProblem] {
        var problems: [EvidenceProblem] = []
        func damaged(_ rule: String, _ detail: String) { problems.append(.damaged("zero-enable-windows.json", rule, detail)) }
        // 名单太长时只列前几条，余下的写个数
        func listed(_ names: [String]) -> String {
            names.count > 6 ? names.prefix(6).joined(separator: "、") + " 等 \(names.count) 条" : names.joined(separator: "、")
        }

        // 数量：文件里的条数对 summary.json 记的总数，按起算点的条数对分类计数
        if let count = expectations.summaryCount, UInt64(entries) != count {
            damaged("条数与 summary.json 记的登记数对得上", "文件里 \(entries) 条，summary.json 的 zeroEnableWindows 是 \(count)")
        }
        let kinds = zeroEnableKinds(windows)
        if let recorded = expectations.summaryKinds {
            let different = Set(recorded.keys).union(kinds.keys).filter { (recorded[$0] ?? 0) != (kinds[$0] ?? 0) }.sorted()
            if !different.isEmpty {
                damaged("各起算点的条数与 summary.json 记的对得上",
                        different.map { "\($0)：清单里 \(kinds[$0] ?? 0) 条，摘要里 \(recorded[$0] ?? 0) 条" }.joined(separator: "；"))
            }
        }

        // 身份：同一条断言（哪一局、哪个实例、从哪里起算）只登记一次
        var firstSeen: [String: Int] = [:]
        var duplicates: [String] = []
        for (index, window) in windows.enumerated() {
            let identity = "\(window.label) / \(window.instance) / \(window.after)"
            if let first = firstSeen[identity] { duplicates.append("\(identity)（第 \(first) 条与第 \(index + 1) 条）") } else { firstSeen[identity] = index + 1 }
        }
        if !duplicates.isEmpty { damaged("同一条断言不重复登记", duplicates.joined(separator: "；")) }

        // 倒数段：按局次记录，每局每个参赛实例一条。清单里登记过倒数段（或者摘要的分类计数里有），这个驱动就会登记倒数段，哪一段都不能少；
        // 一条都没有、摘要里也没有的，是更早的驱动，不算缺（那些证据的倒数段照样按局次记录判）
        let registeredCountdown = Set(windows.filter { $0.after == "armed" }.map { RegistryExpectations.Pair(label: $0.label, instance: $0.instance) })
        let expectedCountdown = Set(expectations.countdown)
        let stray = registeredCountdown.subtracting(expectedCountdown).sorted { ($0.label, $0.instance) < ($1.label, $1.instance) }
        if !stray.isEmpty {
            damaged("登记的倒数段断言都对得上一局的参赛实例", "多出：" + listed(stray.map { "\($0.label) / \($0.instance)" }))
        }
        if !registeredCountdown.isEmpty || (expectations.summaryKinds?["armed"] ?? 0) > 0 {
            let missing = expectedCountdown.subtracting(registeredCountdown).sorted { ($0.label, $0.instance) < ($1.label, $1.instance) }
            if !missing.isEmpty { damaged("每局每个参赛实例都登记了倒数段断言", "缺：" + listed(missing.map { "\($0.label) / \($0.instance)" })) }
        }

        // 场景登记的断言：对照联测计划。这一轮没跑到的局（标签不在局次记录里）不算缺
        let planned = Set(expectations.planned)
        let registered = Set(windows.filter { $0.after != "armed" }.map { RegistryExpectations.Planned(label: $0.label, instance: $0.instance, after: $0.after) })
        let missingPlan = planned.filter { expectations.roundLabels.contains($0.label) && !registered.contains($0) }
            .sorted { ($0.label, $0.instance, $0.after) < ($1.label, $1.instance, $1.after) }
        if !missingPlan.isEmpty { damaged("联测计划里场景登记的断言都在", "缺：" + listed(missingPlan.map { "\($0.label) / \($0.instance) / \($0.after)" })) }
        let extra = registered.filter { !planned.contains($0) }.sorted { ($0.label, $0.instance, $0.after) < ($1.label, $1.instance, $1.after) }
        if !extra.isEmpty { damaged("登记的场景断言都在联测计划里", "多出：" + listed(extra.map { "\($0.label) / \($0.instance) / \($0.after)" })) }
        return problems
    }

    /// summary.json 里与登记清单有关的两个数：zeroEnableWindows（登记总数）与 zeroEnableWindowKinds（各起算点几条；更早的摘要没有这一项）。
    /// 文件不在、或者里面没有这一项：都不算问题，countPresent = false。有却读不出来：记一条失败问题，两个数都不采信。
    public static func summaryRegistry(text: String?) -> (countPresent: Bool, count: UInt64?, kinds: [String: UInt64]?, problem: EvidenceProblem?) {
        guard let text else { return (false, nil, nil, nil) }
        guard let object = EvidenceValue.parseObject(text) else {
            return (true, nil, nil, .damaged("summary.json", "是合法的 JSON 对象", "不是合法的 JSON，解析不出来"))
        }
        var countPresent = false
        var count: UInt64?
        var kinds: [String: UInt64]?
        var problem: EvidenceProblem?
        if object["zeroEnableWindows"] != nil {
            countPresent = true
            if let recorded = EvidenceValue.unsignedInteger(object["zeroEnableWindows"]) {
                count = recorded
            } else {
                problem = .damaged("summary.json", "zeroEnableWindows 是非负整数（登记过的零使能断言数）",
                                   "zeroEnableWindows 读到 \(EvidenceValue.describe(object["zeroEnableWindows"]))")
            }
        }
        if problem == nil, object["zeroEnableWindowKinds"] != nil {
            let rule = "zeroEnableWindowKinds 是「起算点 → 非负整数」"
            if let listed = EvidenceValue.object(object["zeroEnableWindowKinds"]) {
                var recorded: [String: UInt64] = [:]
                var faults: [String] = []
                for (kind, value) in listed.sorted(by: { $0.key < $1.key }) {
                    if let number = EvidenceValue.unsignedInteger(value) { recorded[kind] = number } else { faults.append("\(kind) 读到 \(EvidenceValue.describe(value))") }
                }
                if faults.isEmpty {
                    kinds = recorded
                } else {
                    problem = .damaged("summary.json", rule, "zeroEnableWindowKinds 里\(faults.joined(separator: "，"))")
                }
            } else {
                problem = .damaged("summary.json", rule, "zeroEnableWindowKinds 读到 \(EvidenceValue.describe(object["zeroEnableWindowKinds"]))")
            }
        }
        // 有一样读不出来，两个数就都不采信
        if problem != nil { return (countPresent, nil, nil, problem) }
        return (countPresent, count, kinds, nil)
    }

    // MARK: latencies.json

    /// 联测时记下的一个关键时刻（事件 → 首个失能包）。
    public struct LatencyRecord: Equatable, Sendable {
        public var name: String
        public var instance: String
        /// 事件处理完的时刻。
        public var at: UInt64
        /// 编排器发出命令的时刻；没记时为 nil。
        public var issued: UInt64?
        /// 合格上限（毫秒）。没记时为 nil：只重算数值，不下判定。
        public var limitMilliseconds: Double?
        /// 事件之后不该有的使能包从哪里数起。没记、又没有发出时刻可以推断的，是 nil：口径定不下来，由判定记未验证（#413）。
        public var after: LatencyStart.After?
        /// 文件里记下的读数（首个失能包、数起的时刻、毫秒数）。离线重算时拿它与按控制包记录重算的结果对照（#408）；联测时是空的。
        public var claim: LatencyClaim

        public init(name: String, instance: String, at: UInt64, issued: UInt64?, limitMilliseconds: Double?,
                    after: LatencyStart.After? = .firstDisabled, claim: LatencyClaim = LatencyClaim()) {
            self.name = name
            self.instance = instance
            self.at = at
            self.issued = issued
            self.limitMilliseconds = limitMilliseconds
            self.after = after
            self.claim = claim
        }
    }

    /// latencies.json 里记下的读数。absent = 这一版格式没记这一项；nothing = 记的是 null；value = 记下的值。
    public struct LatencyClaim: Equatable, Sendable {
        public enum Reading<Value: Equatable & Sendable>: Equatable, Sendable {
            case absent
            case nothing
            case value(Value)
        }

        public var firstDisabledPacket: Reading<UInt64> = .absent
        public var countFrom: Reading<UInt64> = .absent
        public var millisecondsAfterHandled: Reading<Double> = .absent
        public var millisecondsAfterIssued: Reading<Double> = .absent
        /// 当时的窗口终点。离线重算的窗口可能比它长（更早的驱动取终点取得早）：记下的首个失能包在它之后的，不算对不上。
        public var windowEnd: Reading<UInt64> = .absent
        public init() {}

        /// 有没有记下任何一项读数。
        public var isEmpty: Bool {
            firstDisabledPacket == .absent && countFrom == .absent && millisecondsAfterHandled == .absent && millisecondsAfterIssued == .absent && windowEnd == .absent
        }
    }

    /// 一条停机时延记录判下来的结果。
    public enum LatencyJudgment: Equatable, Sendable {
        /// 这一条一段都判不了：记未验证。
        case unverified(name: String, reason: String)
        /// 判得了的检查（联测与离线重算共用同一句名称）；判不了的那部分另记一条未验证，没有就是 nil。
        case checked(name: String, passed: Bool, problems: [String], unverifiedName: String?, unverifiedReason: String?)
    }

    /// 使能包从哪里数起。口径定得出来按口径（LatencyStart）；定不出来的（更早的格式没记发出时刻与 after）退而从首个失能包数起——
    /// 无论哪种事件，首个失能包之后都不该再有使能包，这一段照样判得了。事件之后没有失能包、口径又定不出来的，是 nil：数不了。
    public static func latencyCountFrom(after: LatencyStart.After?, at: UInt64, firstDisabled: UInt64?) -> UInt64? {
        if let after { return LatencyStart.countFrom(after: after, at: at, firstDisabled: firstDisabled) }
        return firstDisabled
    }

    /// 这一格的毫秒数；读数离谱时只算出离谱的数，不崩溃。
    private static func milliseconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1_000_000 }

    /// 一条停机时延记录怎么判（#408、#413）。`firstDisabled` 与 `evidence` 是按控制包记录重算出来的：
    /// 事件之后的首个失能包，以及这段窗口的记录站不站得住、盖不盖得住、从数起的时刻之后有几个使能包（数不了的是 nil）。
    /// 记了合格上限、口径也定得出来的，时延与事件之后的使能包一起判，名称与联测时同一句。其余按「判得了多少判多少」：
    /// 没记上限的，使能包照样判，上限点名记未验证；只计时的外部事件本来就没有上限，不记未验证；
    /// 口径定不出来的，从首个失能包之后判，那一段没有使能包也只算未验证——事件到首个失能包之间没判。
    public static func latencyJudgment(_ moment: LatencyRecord, firstDisabled: UInt64?, evidence: NoEnableCheck.Verdict?,
                                       windowSeconds: Double) -> LatencyJudgment {
        let who = "\(moment.name)：\(moment.instance)"
        let none = "到窗口结束（\(String(format: "%.2f", windowSeconds)) 秒后）都没有看到失能控制包"
        let limitText = moment.limitMilliseconds.map { String(format: "%.0f", $0) } ?? "—"
        // 更早的格式没记发出时刻（也没记 after）：数起的口径定不下来
        let noIssued = "这份 latencies.json 没记发出时刻、也没记 after：使能包从哪里数起定不下来，事件到首个失能包之间没判"
        let firstGeneration = "这份 latencies.json 没记发出时刻、也没记合格上限与 after（更早的格式）：时延上限没判；使能包从哪里数起定不下来，事件到首个失能包之间没判"
        let kindKnown = moment.after != nil

        guard let first = firstDisabled else {
            // 处理完之后到窗口结束都没有失能包：不管有没有上限都不该发生。使能包从处理完那一刻数起，数到几个写几个
            if moment.after == .handled, moment.limitMilliseconds == nil {
                return .checked(name: "\(who) 处理完之后到下一次武装前使能包 \(evidence?.enabledPackets ?? 0) 个", passed: false,
                                problems: enableProblems(evidence) + [none], unverifiedName: nil, unverifiedReason: nil)
            }
            if moment.limitMilliseconds != nil, kindKnown {
                return .checked(name: "\(who) 在 \(limitText) ms 内发出首个失能控制包", passed: false, problems: [none], unverifiedName: nil, unverifiedReason: nil)
            }
            // 只计时的外部事件：使能包从首个失能包数起，没有失能包就没法判。口径定不下来的同理，上限与口径一并写明
            if moment.after == .firstDisabled { return .unverified(name: "\(who) 首个失能控制包之后到下一次武装前的零使能包", reason: none + "：从首个失能包数起的使能包没法判") }
            return .unverified(name: "\(who) 的停机时延，以及之后到下一次武装前的零使能包",
                               reason: none + "；" + (moment.limitMilliseconds == nil ? firstGeneration : noIssued))
        }

        let sinceDone = milliseconds(first &- moment.at)
        let verdict = evidence ?? NoEnableCheck.rejected(["这一段的控制包记录没有读出来"])
        func exceeded(_ limit: Double) -> [String] { sinceDone > limit ? ["首个失能包在 \(String(format: "%.2f", sinceDone)) ms，超过上限"] : [] }
        let afterwards = verdict.enabledPackets

        // 记了上限、口径也定得出来：时延与事件之后的使能包一起判
        if let limit = moment.limitMilliseconds, kindKnown {
            return .checked(name: "\(who) 在 \(String(format: "%.2f", sinceDone)) ms 内发出首个失能控制包（上限 \(limitText) ms），之后到下一次武装前使能包 \(afterwards) 个",
                            passed: sinceDone <= limit && verdict.passed, problems: exceeded(limit) + enableProblems(verdict), unverifiedName: nil, unverifiedReason: nil)
        }
        switch (moment.after, moment.limitMilliseconds) {
        case (.some(.firstDisabled), nil):
            return .checked(name: "\(who) 首个失能控制包在 \(String(format: "%.2f", sinceDone)) ms（只计时，没有合格上限），之后到下一次武装前使能包 \(afterwards) 个",
                            passed: verdict.passed, problems: enableProblems(verdict), unverifiedName: nil, unverifiedReason: nil)
        case (.some(.handled), nil):
            // 当前格式里命令类事件都记合格上限。没记的判不了上限，点名记未验证；事件之后的使能包不靠上限，照样判
            return .checked(name: "\(who) 处理完之后到下一次武装前使能包 \(afterwards) 个", passed: verdict.passed, problems: enableProblems(verdict),
                            unverifiedName: "\(who) 的停机时延上限", unverifiedReason: "latencies.json 这一条没记合格上限：命令类事件都记，时延上限没判")
        case (_, .some(let limit)):
            // 到这儿口径还没定下来（没记发出时刻）却记了上限：上限照判。使能包只能从首个失能包之后判，判不出的那一段记未验证；判得出的那一段有问题照样不通过
            let clear = verdict.passed
            return .checked(name: "\(who) 在 \(String(format: "%.2f", sinceDone)) ms 内发出首个失能控制包（上限 \(limitText) ms）",
                            passed: sinceDone <= limit && clear, problems: exceeded(limit) + enableProblems(verdict),
                            unverifiedName: clear ? "\(who) 事件之后到下一次武装前的使能包" : nil,
                            unverifiedReason: clear ? noIssued + "。首个失能包之后到下一次武装前没有使能包" : nil)
        case (nil, nil):
            // 首版格式：上限与口径都没记。首个失能包之后有使能包的，无论哪种事件都不该有，不通过；没有的只算未验证
            if verdict.passed {
                return .unverified(name: "\(who) 的停机时延，以及之后到下一次武装前的零使能包", reason: firstGeneration + "。首个失能包之后到下一次武装前没有使能包")
            }
            return .checked(name: "\(who) 首个失能控制包之后到下一次武装前使能包 \(afterwards) 个", passed: false, problems: enableProblems(verdict),
                            unverifiedName: nil, unverifiedReason: nil)
        }
    }

    /// 不通过的原因里与使能包有关的那几条：之后又使能了几个、记录站不住或盖不住。失败明细只写真正没满足的。
    private static func enableProblems(_ verdict: NoEnableCheck.Verdict?) -> [String] {
        guard let verdict else { return [] }
        return (verdict.enabledPackets > 0 ? ["之后仍有 \(verdict.enabledPackets) 个使能包"] : []) + verdict.problems
    }

    /// latencies.json 记下的读数与按控制包记录重算的对不对得上（#408）。返回对不上的说明，每条不带是哪一条（调用方加）；对得上、或者这一版格式没记的，是空的。
    /// 只核对其中的几个点：首个失能包、数起的时刻、两个毫秒数。窗口里读到几个包那类数与窗口终点有关，更早的驱动终点取得早，不比。
    public static func latencyReadingProblems(_ claim: LatencyClaim, moment: LatencyRecord, firstDisabled: UInt64?, windowEnd: UInt64) -> [String] {
        var problems: [String] = []
        func value<Value>(_ reading: LatencyClaim.Reading<Value>) -> Value? {
            if case .value(let stored) = reading { return stored }
            return nil
        }
        func milliseconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1_000_000 }
        func shown(_ value: Double) -> String { String(format: "%.6f", value) }
        func differs(_ recorded: Double, _ recomputed: Double) -> Bool { abs(recorded - recomputed) > 5e-7 }

        // 首个失能包。记的是 null 而重算找得到一个时，那个包要落在当时记下的窗口终点之前才算对不上：更早的驱动终点取得早，窗口里本来就没有它
        let recordedEnd = value(claim.windowEnd) ?? windowEnd
        switch claim.firstDisabledPacket {
        case .absent:
            break
        case .nothing:
            if let first = firstDisabled, first <= recordedEnd { problems.append("首个失能包记的是 null，按控制包记录重算是 \(first)") }
        case .value(let recorded):
            if let first = firstDisabled {
                if first != recorded, recorded <= windowEnd { problems.append("首个失能包记的是 \(recorded)，按控制包记录重算是 \(first)") }
            } else if recorded <= windowEnd {
                problems.append("首个失能包记的是 \(recorded)，按控制包记录重算到窗口结束都没有失能包")
            }
        }
        // 数起的时刻：口径定得出来才比
        if let first = firstDisabled, moment.after != nil {
            let want = latencyCountFrom(after: moment.after, at: moment.at, firstDisabled: first)
            let wantText = want.map(String.init) ?? "null"
            switch claim.countFrom {
            case .absent:
                break
            case .nothing:
                if want != nil { problems.append("countFrom 记的是 null，按这一条的口径应是 \(wantText)") }
            case .value(let recorded):
                if recorded != want { problems.append("countFrom 记的是 \(recorded)，按这一条的口径应是 \(wantText)") }
            }
        }
        // 毫秒数
        if let first = firstDisabled {
            let handled = milliseconds(first &- moment.at)
            switch claim.millisecondsAfterHandled {
            case .absent:
                break
            case .nothing:
                problems.append("millisecondsAfterHandled 记的是 null，按控制包记录重算是 \(shown(handled)) ms")
            case .value(let recorded):
                if differs(recorded, handled) { problems.append("millisecondsAfterHandled 记的是 \(shown(recorded)) ms，按控制包记录重算是 \(shown(handled)) ms") }
            }
            // 发出之后的毫秒数：发出时刻早于或等于首个失能包时从发出时刻算，否则（证据坏了）从处理完的时刻算。没记发出时刻的不比
            if let issued = moment.issued {
                let afterIssued = milliseconds(first &- (issued <= first ? issued : moment.at))
                switch claim.millisecondsAfterIssued {
                case .absent:
                    break
                case .nothing:
                    problems.append("millisecondsAfterIssued 记的是 null，按控制包记录重算是 \(shown(afterIssued)) ms")
                case .value(let recorded):
                    if differs(recorded, afterIssued) { problems.append("millisecondsAfterIssued 记的是 \(shown(recorded)) ms，按控制包记录重算是 \(shown(afterIssued)) ms") }
                }
            }
        }
        return problems
    }

    private static let completeMoment = "moments 的每一条都读得出名称、实例、事件时刻、合格上限与使能包从哪里数起（after，与发出时刻、事件时刻对得上）"

    /// latencies.json：联测时记下的关键时刻。
    /// 自相矛盾的（发出时刻晚于处理完成的时刻、after 与两个时刻对不上）、读数读不出来的，记失败问题、这一条不往下判（#408）。
    /// 更早的驱动没记发出时刻与合格上限的不算问题：读成 nil，判得了多少判多少（#413）。
    public static func latencies(text: String?) -> (moments: [LatencyRecord], problems: [EvidenceProblem]) {
        var moments: [LatencyRecord] = []
        var problems: [EvidenceProblem] = []
        guard let text else { return (moments, problems) }
        guard let object = EvidenceValue.parseObject(text), let entries = EvidenceValue.array(object["moments"]) else {
            problems.append(.damaged("latencies.json", "是带 moments 数组的 JSON 对象", "解析不出来"))
            return (moments, problems)
        }
        // 整份文件每一条都没记发出时刻、或都没记合格上限：是更早的驱动写的格式，不是证据缺损（#413）。
        // 别的条目有、这一条没有，才是证据不全
        let records = entries.map { EvidenceValue.object($0) }
        let anyIssued = records.contains { $0?["tIssued"] != nil }
        let anyLimit = records.contains { $0?["limitMilliseconds"] != nil }
        for (index, value) in entries.enumerated() {
            let position = "第 \(index + 1) 条"
            guard let entry = EvidenceValue.object(value) else {
                problems.append(.damaged("latencies.json", completeMoment, "\(position)不是 JSON 对象"))
                continue
            }
            // 必需字段逐个取值；说明里只列不对的那几个，各自写着读到了什么
            let name = EvidenceValue.text(entry["name"]).flatMap { $0.isEmpty ? nil : $0 }
            let instance = EvidenceValue.text(entry["instance"]).flatMap { instances.contains($0) ? $0 : nil }
            let at = EvidenceValue.timestamp(entry["tEvent"])
            guard let name, let instance, let at else {
                func wrong(_ field: String, _ value: Any?) -> String? { value == nil ? "\(field) \(EvidenceValue.describe(entry[field]))" : nil }
                let faults = [wrong("name", name), wrong("instance", instance), wrong("tEvent", at)].compactMap { $0 }
                problems.append(.damaged("latencies.json", completeMoment, "\(position)：\(faults.joined(separator: "，"))"))
                continue
            }
            let who = "\(position)（\(instance) \(name)）"
            // 发出时刻。整份文件每一条都没记的是更早的驱动写的格式，不算问题（#413）；别的条目有、这一条没有，才是证据不全。
            // 写了就得读得出；写的是 null 等于没记
            var issued: UInt64?
            if entry["tIssued"] != nil, !EvidenceValue.isNull(entry["tIssued"]) {
                if let value = EvidenceValue.timestamp(entry["tIssued"]) {
                    issued = value
                } else {
                    problems.append(.damaged("latencies.json", "tIssued 是非负整数时间戳",
                                             "\(who)读到 \(EvidenceValue.describe(entry["tIssued"]))，这一段只按事件处理完的时刻算"))
                }
            } else if entry["tIssued"] == nil, anyIssued {
                problems.append(.damaged("latencies.json", "tIssued 是非负整数时间戳", "\(who)tIssued 没有这一项（别的条目有）"))
                continue
            }
            // 命令先发出、实例才处理完：发出时刻晚于处理完成的时刻，时序不成立（#408）
            if let issued, issued > at {
                problems.append(.damaged("latencies.json", "命令类事件的发出时刻不晚于处理完成的时刻（tIssued ≤ tEvent）",
                                         "\(who)tIssued \(issued) 晚于 tEvent \(at)"))
                continue
            }
            // 合格上限：没记（null，或整份文件都没有）的只重算数值；别的条目有、这一条没有，才是证据不全
            var limit: Double?
            if entry["limitMilliseconds"] != nil, !EvidenceValue.isNull(entry["limitMilliseconds"]) {
                if let value = EvidenceValue.positiveNumber(entry["limitMilliseconds"]), value <= maxLimitMilliseconds {
                    limit = value
                } else {
                    problems.append(.damaged("latencies.json", "limitMilliseconds 是不超过 \(Int(maxLimitMilliseconds)) 的正数或 null",
                                             "\(who)读到 \(EvidenceValue.describe(entry["limitMilliseconds"]))"))
                    continue
                }
            } else if entry["limitMilliseconds"] == nil, anyLimit {
                problems.append(.damaged("latencies.json", "limitMilliseconds 是不超过 \(Int(maxLimitMilliseconds)) 的正数或 null",
                                         "\(who)limitMilliseconds 没有这一项（别的条目有）"))
                continue
            }
            // after：使能包从哪里数起。种类由两个时刻定：命令是先发出、实例再处理的，发出时刻早于事件时刻的是命令类（从处理完那一刻数起）；
            // 外部计时的事件发出时刻就是事件时刻（实例要到失能才知道，从首个失能包数起）。更早的证据没记 after，就按这个推断；
            // 记了也不能替它改口径——写了却与两个时刻对不上的，这一条判失败、不往下算。
            // 没记发出时刻就核对不了：没记 after 的口径定不下来（after = nil），不按命令类从严推断——外部计时的事件要到失能才知道出了事，
            // 那之前的使能包是正当的，推断成命令类会把它们数成违规（#413）；记了 after 的没有两个时刻核对，判失败
            let inferred: LatencyStart.After? = issued.map { $0 == at ? .firstDisabled : .handled }
            let recordedAfter = entry["after"]
            let after: LatencyStart.After?
            if recordedAfter == nil || EvidenceValue.isNull(recordedAfter) {
                after = inferred
            } else if let text = EvidenceValue.text(recordedAfter), let read = LatencyStart.After(rawValue: text), read == inferred {
                after = read
            } else if let text = EvidenceValue.text(recordedAfter), LatencyStart.After(rawValue: text) != nil {
                let rule = inferred == nil ? "记了 after 就得记发出时刻（拿发出时刻与事件时刻核对口径）"
                    : "after 是 \(inferred == .handled ? "handled（发出时刻早于事件时刻）" : "firstDisabled（发出时刻等于事件时刻）")"
                problems.append(.damaged("latencies.json", rule, "\(who)after 读到 字符串「\(text)」，tIssued \(EvidenceValue.describe(entry["tIssued"]))"))
                continue
            } else {
                let want = (inferred ?? .handled) == .handled ? "handled（发出时刻早于事件时刻）" : "firstDisabled（发出时刻等于事件时刻）"
                problems.append(.damaged("latencies.json", "after 是 \(want)", "\(who)读到 \(EvidenceValue.describe(recordedAfter))"))
                continue
            }
            // 记下的读数：时间戳或 null（毫秒数是非负数或 null）。读不出来的记失败、这一条不往下判
            var claim = LatencyClaim()
            var unreadable: [String] = []
            func timestampReading(_ key: String) -> LatencyClaim.Reading<UInt64> {
                guard let value = entry[key] else { return .absent }
                if EvidenceValue.isNull(value) { return .nothing }
                guard let read = EvidenceValue.timestamp(value) else {
                    unreadable.append("\(key) 读到 \(EvidenceValue.describe(value))")
                    return .absent
                }
                return .value(read)
            }
            func millisecondsReading(_ key: String) -> LatencyClaim.Reading<Double> {
                guard let value = entry[key] else { return .absent }
                if EvidenceValue.isNull(value) { return .nothing }
                guard let read = EvidenceValue.nonNegativeNumber(value) else {
                    unreadable.append("\(key) 读到 \(EvidenceValue.describe(value))")
                    return .absent
                }
                return .value(read)
            }
            claim.firstDisabledPacket = timestampReading("firstDisabledPacket")
            claim.countFrom = timestampReading("countFrom")
            claim.millisecondsAfterHandled = millisecondsReading("millisecondsAfterHandled")
            claim.millisecondsAfterIssued = millisecondsReading("millisecondsAfterIssued")
            claim.windowEnd = timestampReading("windowEnd")
            if !unreadable.isEmpty {
                problems.append(.damaged("latencies.json", "记下的读数是时间戳或 null（毫秒数是非负数或 null）", "\(who)\(unreadable.joined(separator: "，"))"))
                continue
            }
            moments.append(LatencyRecord(name: name, instance: instance, at: at, issued: issued, limitMilliseconds: limit, after: after, claim: claim))
        }
        return (moments, problems)
    }

    /// summary.json 里的待验提交号；读不出来返回 nil。
    public static func baselineSHA(text: String?) -> String? {
        guard let text, let object = EvidenceValue.parseObject(text) else { return nil }
        return EvidenceValue.text(object["baselineSHA"])
    }
}

// MARK: - 承重的相减

public enum EvidenceArithmetic {
    /// a − b，超出有符号 64 位时取边界值。时间戳先经 EvidenceValue.timestamp 限定在 2^63 以内，这里再兜一层：
    /// 坏数据只会算出离谱的数、让断言不通过，不会崩溃。
    public static func difference(_ a: UInt64, _ b: UInt64) -> Int64 {
        // 先在无符号里减出差值的绝对值，再看它落不落在有符号范围内：不能直接把两个读数按位重解释成有符号数再相减，
        // 2^63 以上的读数重解释之后是负数，减出来的符号和数值都不对。负方向的边界正好是 2^63，不用再分
        let (magnitude, aFirst) = a >= b ? (a - b, true) : (b - a, false)
        if magnitude >= UInt64(1) << 63 { return aFirst ? .max : .min }
        return aFirst ? Int64(magnitude) : -Int64(magnitude)
    }
}
