import Foundation

// MARK: - 无头宿主的权限天花板与人工策略文件（AI CLI Phase 2，ADR-0023）
//
// 没有桌面宿主时，CLI 可以自启一个只认本机回环的无头宿主。它的权限在内核里钳死：
// - 档位最高到 Sim-Only，策略里写了更高的档位也按 Sim-Only 执行，护栏逐项取更严的一边；
// - 「允许控制真机」与两项高危维护操作在任何无头策略下都是关的，策略文件写 true 也不算数；
// - 人工策略文件只读、只在宿主启动时读一次。文件读不出来或写得不对时按只读运行，不猜人的意思。
//
// 这一层是纯逻辑。回环目标本身的核验在 AIPolicy.verify，这里不重复。

public enum AIHeadlessCeiling {
    /// 无头宿主能持有的最高档位。
    public static let maximumLevel: AIPermissionLevel = .simOnly

    /// 给 AI 看的天花板名字，进 schema 与 policy。
    public static func name(for level: AIPermissionLevel) -> String {
        switch level {
        case .off: return "off"
        case .readOnly: return "read-only"
        case .simOnly: return "sim-only"
        case .askBeforeAct: return "ask-before-act"
        case .benchTuning: return "bench-tuning"
        case .fullAccess: return "full-access"
        }
    }

    /// 把一份策略收敛到无头天花板之内。
    ///
    /// 档位被压低时护栏不照搬原来的：从天花板那一档的默认护栏出发，逐项取更严的一边。
    /// 一份 Full-Access 的策略到了无头宿主手上，不该连带保留只有 Full-Access 才默认带的 Practice 与长时长。
    public static func clamp(_ policy: AIPolicy) -> AIPolicy {
        var clamped = policy
        if clamped.level > maximumLevel {
            clamped.level = maximumLevel
            clamped.guardrails = AIGuardrails.intersecting(clamped.guardrails, AIGuardrails.preset(for: maximumLevel))
        }
        clamped.guardrails.allowRealRobot = false
        clamped.guardrails.allowRestartRobotCode = false
        clamped.guardrails.allowRebootRoboRIO = false
        return clamped
    }

    /// 一份策略在无头宿主上是否原样成立（没被钳过）。
    public static func isWithinCeiling(_ policy: AIPolicy) -> Bool {
        clamp(policy) == policy
    }
}

public extension AIGuardrails {
    /// 两份护栏都允许的交集：数值取小，集合取交集，开关取与。
    ///
    /// 主题前缀白名单留空表示不限主题，所以「空 ∩ X」就是 X。两份都非空时，一个主题要同时匹配两边的
    /// 某个前缀：只有互为前缀的两个前缀才有公共主题，取其中较长的那个。交集为空时没有清单能表达「什么都不许写」
    /// （空清单反而是不限主题），这时直接关掉 NT4 写入。
    static func intersecting(_ a: AIGuardrails, _ b: AIGuardrails) -> AIGuardrails {
        var result = AIGuardrails()
        result.allowRealRobot = a.allowRealRobot && b.allowRealRobot
        result.maxEnableDurationSeconds = min(a.maxEnableDurationSeconds, b.maxEnableDurationSeconds)
        result.leaseIntervalSeconds = min(a.leaseIntervalSeconds, b.leaseIntervalSeconds)
        result.maxStickMagnitude = min(a.maxStickMagnitude, b.maxStickMagnitude)
        result.allowedModes = a.allowedModes.intersection(b.allowedModes)
        result.allowVirtualInput = a.allowVirtualInput && b.allowVirtualInput
        result.allowNT4Write = a.allowNT4Write && b.allowNT4Write
        let left = a.nt4WritePrefixAllowlist
        let right = b.nt4WritePrefixAllowlist
        if left.isEmpty {
            result.nt4WritePrefixAllowlist = right
        } else if right.isEmpty {
            result.nt4WritePrefixAllowlist = left
        } else {
            var common: Set<String> = []
            for p in left {
                for q in right where p.hasPrefix(q) || q.hasPrefix(p) {
                    common.insert(p.count >= q.count ? p : q)
                }
            }
            if common.isEmpty {
                result.allowNT4Write = false
            } else {
                result.nt4WritePrefixAllowlist = Array(common)
            }
        }
        result.requirePerEnableApproval = a.requirePerEnableApproval || b.requirePerEnableApproval
        result.allowRestartRobotCode = a.allowRestartRobotCode && b.allowRestartRobotCode
        result.allowRebootRoboRIO = a.allowRebootRoboRIO && b.allowRebootRoboRIO
        result.idleRevokeSeconds = min(a.idleRevokeSeconds, b.idleRevokeSeconds)
        return result
    }
}

// MARK: 人工策略文件

/// 无头模式下人维护的只读策略文件。AI 没有写它的接口；宿主只读。
/// 策略文件的读数结果里的失败原因。
public struct AIPolicyFileDefect: Error, Sendable, Equatable {
    public let reason: String
}

public enum AIPolicyFile {
    public static let fileName = "ai-headless-policy.json"
    public static let maximumFileBytes = 64 * 1024
    public static let pathEnvironment = "MATCHSTICKS_DRIVER_STAION_AI_POLICY_FILE"

    public enum Source: String, Sendable {
        /// 没有文件，用无头默认值（Sim-Only 预设）
        case `default` = "default"
        /// 按人工策略文件
        case file = "file"
        /// 文件在但不可用，按只读运行
        case failedClosed = "failedClosed"
    }

    public struct Loaded: Sendable, Equatable {
        /// 最终生效的初始策略，已经收敛到无头天花板之内
        public let policy: AIPolicy
        public let source: Source
        /// 文件不可用时的机器可读原因；其余为 nil
        public let defect: String?

        public var json: AIJSON {
            var object: [String: AIJSON] = ["source": .string(source.rawValue)]
            if let defect { object["defect"] = .string(defect) }
            return .object(object)
        }
    }

    /// 无头默认策略：Sim-Only 预设，收敛到天花板之内。
    public static let headlessDefault = AIHeadlessCeiling.clamp(AIPolicy.preset(.simOnly))

    /// 文件读不出来、写得不对时的落点：只读。能看，不能控制。
    public static let failedClosed = AIHeadlessCeiling.clamp(AIPolicy(level: .readOnly))

    /// 人工策略文件的默认位置：应用数据目录下，与日志目录同级。环境变量 pathEnvironment 可换成别的路径。
    public static func defaultPath(
        fileManager: FileManager = .default,
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> String {
        if let path = environment(pathEnvironment), !path.isEmpty { return (path as NSString).expandingTildeInPath }
        let base: URL
        if let override = environment(AppSupportDirectory.overrideEnvironmentKey), !override.isEmpty {
            base = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
        }
        return base.appendingPathComponent(AppSupportDirectory.name, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false).path
    }

    /// 读策略文件。path 为 nil 或文件不存在，都用无头默认值；文件在但不可用时按只读运行并带上原因。
    public static func load(path: String?, fileManager: FileManager = .default) -> Loaded {
        guard let path, !path.isEmpty else { return Loaded(policy: headlessDefault, source: .default, defect: nil) }
        let url = URL(fileURLWithPath: path)
        if AISafePath.isSymbolicLink(url) {
            return Loaded(policy: failedClosed, source: .failedClosed, defect: "policy_file_is_symbolic_link")
        }
        guard AISafePath.isRegularFile(url) else {
            // 路径上有别的东西（目录、设备）时不算「没有文件」
            if fileManager.fileExists(atPath: url.path) {
                return Loaded(policy: failedClosed, source: .failedClosed, defect: "policy_file_not_regular")
            }
            return Loaded(policy: headlessDefault, source: .default, defect: nil)
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber, number.int64Value > 0 else {
            return Loaded(policy: failedClosed, source: .failedClosed, defect: "policy_file_empty_or_unreadable")
        }
        guard number.int64Value <= Int64(maximumFileBytes) else {
            return Loaded(policy: failedClosed, source: .failedClosed, defect: "policy_file_too_large")
        }
        guard let data = fileManager.contents(atPath: url.path) else {
            return Loaded(policy: failedClosed, source: .failedClosed, defect: "policy_file_unreadable")
        }
        switch decode(data) {
        case .success(let policy):
            return Loaded(policy: AIHeadlessCeiling.clamp(policy), source: .file, defect: nil)
        case .failure(let defect):
            return Loaded(policy: failedClosed, source: .failedClosed, defect: defect.reason)
        }
    }

    /// 解析策略文件的内容。写错任何一项都整体拒绝，不跳过坏项继续用其余的。
    public static func decode(_ data: Data) -> Result<AIPolicy, AIPolicyFileDefect> {
        let json: AIJSON
        do {
            json = try AIJSON.decode(data, maxDepth: 8)
        } catch {
            return .failure(AIPolicyFileDefect(reason: "policy_file_invalid_json"))
        }
        return decode(json)
    }

    /// 同上，内容已经解成 AIJSON。供测试与自检直接调用。
    public static func decode(_ json: AIJSON) -> Result<AIPolicy, AIPolicyFileDefect> {
        guard let fields = json.objectValue else { return .failure(AIPolicyFileDefect(reason: "policy_file_not_an_object")) }
        if let unknown = fields.keys.sorted().first(where: { !["level", "guardrails"].contains($0) }) {
            return .failure(AIPolicyFileDefect(reason: "policy_file_unknown_key_\(AIPolicyFile.identifier(unknown))"))
        }
        let level: AIPermissionLevel
        switch fields["level"] {
        case .string(let text):
            guard let parsed = AIPermissionLevel(rawValue: text) else { return .failure(AIPolicyFileDefect(reason: "policy_file_invalid_level")) }
            level = parsed
        default:
            return .failure(AIPolicyFileDefect(reason: "policy_file_level_required"))
        }
        // 护栏从这一档的默认值出发；文件只改它点名的项
        var guardrails = AIGuardrails.preset(for: level)
        if let named = fields["guardrails"] {
            guard let entries = named.objectValue else { return .failure(AIPolicyFileDefect(reason: "policy_file_invalid_guardrails")) }
            if let defect = apply(entries, to: &guardrails) { return .failure(AIPolicyFileDefect(reason: defect)) }
        }
        return .success(AIPolicy(level: level, guardrails: guardrails))
    }

    /// 当前版本认识的全部护栏键，与 AIGuardrails.json 的键一一对应。
    public static let guardrailKeys: [String] = [
        "allowRealRobot", "maxEnableDurationSeconds", "leaseIntervalSeconds", "maxStickMagnitude", "allowedModes",
        "allowVirtualInput", "allowNT4Write", "nt4WritePrefixAllowlist", "requirePerEnableApproval",
        "allowRestartRobotCode", "allowRebootRoboRIO", "idleRevokeSeconds",
    ]

    /// 把一个任意的键名收成能放进原因标识的 ASCII：不是字母数字的下划线一律换成下划线，长度封顶。
    static func identifier(_ key: String) -> String {
        var text = ""
        for scalar in key.unicodeScalars {
            if text.utf8.count >= 32 { break }
            let ascii = scalar.value <= 0x7F
            let kept = ascii && (scalar.properties.isAlphabetic || ("0"..."9").contains(String(scalar)) || scalar == "_")
            text.unicodeScalars.append(kept ? scalar : "_")
        }
        return text
    }

    /// 按文件点名的项改护栏。任何一项写得不对都返回原因；调用方拿到原因就整份拒绝，
    /// 所以护栏停在改到一半的状态不会被任何人用到。
    private enum Defect: Error {
        case invalid(String)
        case outOfRange(String)
    }

    private static func apply(_ fields: [String: AIJSON], to guardrails: inout AIGuardrails) -> String? {
        if let unknown = fields.keys.sorted().first(where: { !guardrailKeys.contains($0) }) {
            return "policy_file_unknown_guardrail_\(identifier(unknown))"
        }
        func boolean(_ key: String) throws -> Bool? {
            guard let value = fields[key] else { return nil }
            guard let parsed = value.boolValue else { throw Defect.invalid(key) }
            return parsed
        }
        func seconds(_ key: String, within range: ClosedRange<TimeInterval>) throws -> TimeInterval? {
            guard let value = fields[key] else { return nil }
            guard let number = value.doubleValue else { throw Defect.invalid(key) }
            guard number.isFinite, range.contains(number) else { throw Defect.outOfRange(key) }
            return number
        }
        func strings(_ key: String) throws -> [String]? {
            guard let value = fields[key] else { return nil }
            guard let items = value.arrayValue else { throw Defect.invalid(key) }
            var parsed: [String] = []
            for item in items {
                // 空串在白名单里等于「不限主题」，是放宽；明写一个空串多半是笔误，按写错处理
                guard let text = item.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Defect.invalid(key)
                }
                parsed.append(text)
            }
            return parsed
        }
        do {
            if let value = try boolean("allowRealRobot") { guardrails.allowRealRobot = value }
            if let value = try seconds("maxEnableDurationSeconds", within: 0...AIGuardrails.maximumEnableDurationSeconds) {
                guardrails.maxEnableDurationSeconds = value
            }
            if let value = try seconds("leaseIntervalSeconds",
                                       within: AIGuardrails.minimumLeaseIntervalSeconds...AIGuardrails.maximumLeaseIntervalSeconds) {
                guardrails.leaseIntervalSeconds = value
            }
            if let value = try seconds("maxStickMagnitude", within: 0...AIGuardrails.maximumStickMagnitude) {
                guardrails.maxStickMagnitude = value
            }
            if let value = try seconds("idleRevokeSeconds",
                                       within: AIGuardrails.minimumIdleRevokeSeconds...AIGuardrails.maximumIdleRevokeSeconds) {
                guardrails.idleRevokeSeconds = value
            }
            if let value = try strings("allowedModes") {
                var modes: Set<AIRobotMode> = []
                for text in value {
                    guard let mode = AIRobotMode(rawValue: text) else { throw Defect.invalid("allowedModes") }
                    modes.insert(mode)
                }
                guardrails.allowedModes = modes
            }
            if let value = try boolean("allowVirtualInput") { guardrails.allowVirtualInput = value }
            if let value = try boolean("allowNT4Write") { guardrails.allowNT4Write = value }
            if let value = try strings("nt4WritePrefixAllowlist") {
                guard value.count <= AIGuardrails.maximumWritePrefixes,
                      value.allSatisfy({ $0.utf8.count <= AIGuardrails.maximumWritePrefixBytes }) else {
                    throw Defect.outOfRange("nt4WritePrefixAllowlist")
                }
                guardrails.nt4WritePrefixAllowlist = value
            }
            if let value = try boolean("requirePerEnableApproval") { guardrails.requirePerEnableApproval = value }
            if let value = try boolean("allowRestartRobotCode") { guardrails.allowRestartRobotCode = value }
            if let value = try boolean("allowRebootRoboRIO") { guardrails.allowRebootRoboRIO = value }
            return nil
        } catch Defect.invalid(let key) {
            return "policy_file_invalid_\(key)"
        } catch Defect.outOfRange(let key) {
            return "policy_file_out_of_range_\(key)"
        } catch {
            return "policy_file_invalid_guardrails"
        }
    }
}
