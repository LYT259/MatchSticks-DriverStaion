import Foundation

// MARK: - AI 权限策略：档位、护栏、动作判定、限幅（AI CLI Phase 1 内核安全引擎，ADR-0022）
//
// 这一层是纯逻辑，不碰套接字也不碰 DSClient。宿主在每次 AI 发起动作之前调用 evaluate，按结果放行、
// 送审或拒绝；真正让机器人动起来的代码只认这里的判定，不自己另判一遍。
//
// 物理安全底线写在这里，没有任何开关能关掉：
// - 策略只能经宿主的人工入口更新（AIPolicyAuthority.humanUpdate），AI 一侧不存在改策略的方法；
// - 放宽策略必须在失能状态下进行，收紧策略随时生效并带回「立即同步失能」的动作指示；
// - 「允许控制真机」没勾时，配置目标、解析结果、已连接对端三者必须都是本机回环；
// - 虚拟手柄轴值在这里硬裁剪，NaN 与无穷大一律归零；
// - 没有解除急停、没有提升权限：AIAction 里没有这两种动作，协议与 CLI 也不提供。
//
// Phase 1 只开放只读动作；Phase 2（ADR-0023）起控制类动作经无头宿主对回环仿真器开放，判定规则没有变。

/// 结构化错误码。IPC 与 CLI 用同一套，随 `schema` 命令对外自描述。
public enum AIErrorCode: String, Sendable, CaseIterable {
    case deniedByPolicy = "DENIED_BY_POLICY"
    case rejectedByApproval = "REJECTED_BY_APPROVAL"
    case blockedBySafetyGate = "BLOCKED_BY_SAFETY_GATE"
    case exceededLimit = "EXCEEDED_LIMIT"
    case abortedByHuman = "ABORTED_BY_HUMAN"
    case abortedByStopRequest = "ABORTED_BY_STOP_REQUEST"
    case timeoutAutoDisabled = "TIMEOUT_AUTO_DISABLED"
    case rateLimited = "RATE_LIMITED"
    case invalidArgument = "INVALID_ARGUMENT"
    case protocolMismatch = "PROTOCOL_MISMATCH"
    case unauthorized = "UNAUTHORIZED"
    case notConnected = "NOT_CONNECTED"
    case notFound = "NOT_FOUND"
    case unavailable = "UNAVAILABLE"
    case timeout = "TIMEOUT"
    case corruptFile = "CORRUPT_FILE"
    case ioError = "IO_ERROR"
    case methodNotFound = "METHOD_NOT_FOUND"
    case internalError = "INTERNAL_ERROR"

    /// CLI 进程退出码。0 表示成功；这里每个错误类别一个值，避开 1、126–165 这些 shell 另有含义的数。
    public var exitCode: Int32 {
        switch self {
        case .invalidArgument, .methodNotFound: return 2
        case .deniedByPolicy: return 3
        case .rejectedByApproval: return 4
        case .blockedBySafetyGate: return 5
        case .rateLimited: return 6
        case .exceededLimit: return 7
        case .abortedByHuman: return 8
        case .abortedByStopRequest: return 18
        case .timeoutAutoDisabled: return 9
        case .protocolMismatch: return 10
        case .unauthorized: return 11
        case .notConnected: return 12
        case .notFound: return 13
        case .unavailable: return 14
        case .timeout: return 15
        case .corruptFile: return 16
        case .ioError: return 17
        case .internalError: return 70
        }
    }

    /// 给 AI 看的一句话含义，进 schema。
    public var summary: String {
        switch self {
        case .deniedByPolicy: return "The current permission level or guardrails do not allow this action."
        case .rejectedByApproval: return "A human must approve this action first."
        case .blockedBySafetyGate: return "The Driver Station safety gate refused the enable."
        case .exceededLimit: return "A configured limit was exceeded, such as enable duration or message size."
        case .abortedByHuman: return "A human stopped or cut off the AI."
        case .abortedByStopRequest: return "Another session sent disable and ended this operation; the robot was disabled."
        case .timeoutAutoDisabled: return "A lease expired or reached its maximum duration; the robot was disabled."
        case .rateLimited: return "Too many rejections in a short window; the circuit breaker is cooling down."
        case .invalidArgument: return "An argument, name or request is malformed or out of range."
        case .protocolMismatch: return "Protocol version or framing does not match."
        case .unauthorized: return "The session token was rejected."
        case .notConnected: return "There is no connection to read from."
        case .notFound: return "The requested object does not exist."
        case .unavailable: return "The host is not running or cannot be reached, or what was asked needs a part it does not have."
        case .timeout: return "The operation did not finish in time."
        case .corruptFile: return "The file is damaged or is not the format implied by its extension."
        case .ioError: return "Reading or writing a file failed."
        case .methodNotFound: return "The protocol has no such method. It never includes an e-stop reset or a policy change."
        case .internalError: return "An unexpected internal error occurred."
        }
    }

    public var json: AIJSON {
        ["code": .string(rawValue), "exitCode": .int(Int64(exitCode)), "summary": .string(summary)]
    }
}

/// 带稳定错误码的拒绝。reason 是给机器读的短标识（下划线分隔），可以随版本新增但不改含义。
public struct AIDenial: Error, Sendable, Equatable, CustomStringConvertible {
    public let code: AIErrorCode
    public let reason: String
    /// 缺的是哪一项权限或护栏，例如 `allowRealRobot`。与权限无关的拒绝为 nil。
    public let missing: String?
    /// 随拒绝带回去的附加数据（例如损坏文件已经读出来的那部分摘要）。只进传输层与 CLI 的输出，不参与判定。
    public let data: AIJSON?

    public init(code: AIErrorCode, reason: String, missing: String? = nil, data: AIJSON? = nil) {
        self.code = code
        self.reason = reason
        self.missing = missing
        self.data = data
    }

    public var json: AIJSON {
        var object: [String: AIJSON] = ["code": .string(code.rawValue), "reason": .string(reason)]
        if let missing { object["missing"] = .string(missing) }
        return .object(object)
    }

    public var description: String {
        "\(code.rawValue): \(reason)"
    }

    /// 带上「缺的是哪一项」的副本。IPC 的失败帧只把 data 并进错误对象，missing 不并进去就到不了调用方；
    /// 控制类方法的拒绝在宿主里都先过这一道，AI 才看得出该等哪项权限。
    public var withMissingInData: AIDenial {
        guard let missing else { return self }
        var fields = data?.objectValue ?? [:]
        if fields["missing"] == nil { fields["missing"] = .string(missing) }
        return AIDenial(code: code, reason: reason, missing: missing, data: .object(fields))
    }
}

// MARK: 档位与模式

/// 六档权限。顺序即权限从低到高，Off 是进程启动后的默认状态。
public enum AIPermissionLevel: String, Sendable, CaseIterable, Comparable {
    case off
    case readOnly
    case simOnly
    case askBeforeAct
    case benchTuning
    case fullAccess

    private var rank: Int { AIPermissionLevel.allCases.firstIndex(of: self) ?? 0 }

    public static func < (lhs: AIPermissionLevel, rhs: AIPermissionLevel) -> Bool { lhs.rank < rhs.rank }

    /// 空闲撤权的落点：原本就是 Off 的保持 Off，其余降回 Read-Only。
    public var idleFallback: AIPermissionLevel { self == .off ? .off : .readOnly }

    /// 给 AI 看的一句话含义，进 schema 与 welcome 帧。
    public var summary: String {
        switch self {
        case .off: return "The AI interface is closed; sessions are refused."
        case .readOnly: return "Status, console, logs and NetworkTables can be read. Nothing can be controlled."
        case .simOnly: return "Full control of a loopback simulator only. A real robot is always refused."
        case .askBeforeAct: return "Reads pass. Every real-robot action needs a human approval first."
        case .benchTuning: return "Short leased enables and limited virtual input for bench tuning."
        case .fullAccess: return "All modes with longer leases. Human stop still wins and the physical floor still applies."
        }
    }
}

/// 机器人模式白名单的取值。
public enum AIRobotMode: String, Sendable, CaseIterable {
    case teleop
    case autonomous
    case test
    case practice
}

// MARK: 护栏

/// 可勾选的安全护栏。各档位自带一组默认值，人可以按调参阶段微调。
///
/// 数值在赋值时就地收敛到合法区间（NaN 回默认值、越界截断），所以不存在「存了一个非法值」的中间状态：
/// 读到的一定是合法的，限幅与时长判断不必再防一手。
public struct AIGuardrails: Sendable, Equatable {
    public static let maximumEnableDurationSeconds: TimeInterval = 3_600
    public static let minimumLeaseIntervalSeconds: TimeInterval = 0.05
    public static let maximumLeaseIntervalSeconds: TimeInterval = 60
    /// 空闲撤权没有关闭开关：最短 1 秒，最长一天。
    public static let minimumIdleRevokeSeconds: TimeInterval = 1
    public static let maximumIdleRevokeSeconds: TimeInterval = 86_400
    public static let defaultIdleRevokeSeconds: TimeInterval = 600
    /// 轴输出限幅的硬上限：百分比再怎么调也不会超过 100%。
    public static let maximumStickMagnitude: Double = 1
    public static let maximumWritePrefixes = 64
    public static let maximumWritePrefixBytes = 128

    /// 允许控制真机。关闭时只认本机回环目标，默认关闭。
    public var allowRealRobot = false
    /// 单次使能时长上限，秒。0 表示当前档位不允许使能。
    public var maxEnableDurationSeconds: TimeInterval = 0 {
        didSet {
            maxEnableDurationSeconds = AIGuardrails.sanitized(maxEnableDurationSeconds, fallback: 0,
                                                              within: 0...AIGuardrails.maximumEnableDurationSeconds)
        }
    }
    /// 租约续约周期，秒。超过这么久没有续约就自动失能（死人开关）。
    public var leaseIntervalSeconds: TimeInterval = 1 {
        didSet {
            leaseIntervalSeconds = AIGuardrails.sanitized(leaseIntervalSeconds, fallback: 1,
                within: AIGuardrails.minimumLeaseIntervalSeconds...AIGuardrails.maximumLeaseIntervalSeconds)
        }
    }
    /// 虚拟手柄轴输出限幅，0...1。
    public var maxStickMagnitude: Double = 0 {
        didSet { maxStickMagnitude = AIPolicy.clampMagnitude(maxStickMagnitude) }
    }
    /// 允许的模式白名单。
    public var allowedModes: Set<AIRobotMode> = []
    /// 允许 AI 注入摇杆轴、按键与 POV。
    public var allowVirtualInput = false
    /// 允许写 NetworkTables 调参数据。
    public var allowNT4Write = false
    /// NT4 写入的主题前缀白名单。留空表示不限主题。
    public var nt4WritePrefixAllowlist: [String] = [] {
        didSet { nt4WritePrefixAllowlist = AIGuardrails.sanitizedPrefixes(nt4WritePrefixAllowlist) }
    }
    /// 每次真机使能前都要人工确认。
    public var requirePerEnableApproval = true
    /// 高危维护操作，默认关闭，各档位都不自动勾选。
    public var allowRestartRobotCode = false
    public var allowRebootRoboRIO = false
    /// 连续无指令多少秒后自动撤权。
    public var idleRevokeSeconds: TimeInterval = AIGuardrails.defaultIdleRevokeSeconds {
        didSet {
            idleRevokeSeconds = AIGuardrails.sanitized(idleRevokeSeconds, fallback: AIGuardrails.defaultIdleRevokeSeconds,
                within: AIGuardrails.minimumIdleRevokeSeconds...AIGuardrails.maximumIdleRevokeSeconds)
        }
    }

    public init() {}

    /// 各档位的默认护栏。数值是暂定值，见 ADR-0022 待确认项。
    public static func preset(for level: AIPermissionLevel) -> AIGuardrails {
        var guardrails = AIGuardrails()
        switch level {
        case .off, .readOnly:
            break
        case .simOnly:
            guardrails.maxEnableDurationSeconds = 300
            guardrails.maxStickMagnitude = 1
            guardrails.allowedModes = [.teleop, .autonomous, .test]
            guardrails.allowVirtualInput = true
            guardrails.allowNT4Write = true
        case .askBeforeAct:
            guardrails.maxEnableDurationSeconds = 5
            guardrails.maxStickMagnitude = 0.25
            guardrails.allowedModes = [.teleop]
        case .benchTuning:
            guardrails.maxEnableDurationSeconds = 5
            guardrails.maxStickMagnitude = 0.25
            guardrails.allowedModes = [.teleop, .test]
            guardrails.allowVirtualInput = true
            guardrails.allowNT4Write = true
            guardrails.nt4WritePrefixAllowlist = ["/SmartDashboard/", "/Tuning/"]
        case .fullAccess:
            guardrails.maxEnableDurationSeconds = 300
            guardrails.maxStickMagnitude = 1
            guardrails.allowedModes = [.teleop, .autonomous, .test, .practice]
            guardrails.allowVirtualInput = true
            guardrails.allowNT4Write = true
        }
        return guardrails
    }

    static func sanitized(_ value: TimeInterval, fallback: TimeInterval, within range: ClosedRange<TimeInterval>) -> TimeInterval {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    static func sanitizedPrefixes(_ prefixes: [String]) -> [String] {
        var seen = Set<String>()
        var kept: [String] = []
        for prefix in prefixes {
            var trimmed = ""
            var bytes = 0
            for character in prefix.trimmingCharacters(in: .whitespacesAndNewlines) {
                let width = character.utf8.count
                if bytes + width > maximumWritePrefixBytes { break }
                trimmed.append(character)
                bytes += width
            }
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            kept.append(trimmed)
            if kept.count >= maximumWritePrefixes { break }
        }
        return kept.sorted()
    }

    /// 白名单的变化方向。留空等于不限主题，不能按「有没有新条目」来判断松紧。
    static func prefixChange(from current: [String], to proposed: [String]) -> (relaxed: Bool, tightened: Bool) {
        if current.isEmpty { return (relaxed: false, tightened: !proposed.isEmpty) }
        if proposed.isEmpty { return (relaxed: true, tightened: false) }
        return (relaxed: !proposed.allSatisfy(current.contains), tightened: !current.allSatisfy(proposed.contains))
    }

    public var json: AIJSON {
        return [
            "allowRealRobot": .bool(allowRealRobot),
            "maxEnableDurationSeconds": .double(maxEnableDurationSeconds),
            "leaseIntervalSeconds": .double(leaseIntervalSeconds),
            "maxStickMagnitude": .double(maxStickMagnitude),
            "allowedModes": .array(AIRobotMode.allCases.filter { allowedModes.contains($0) }.map { .string($0.rawValue) }),
            "allowVirtualInput": .bool(allowVirtualInput),
            "allowNT4Write": .bool(allowNT4Write),
            "nt4WritePrefixAllowlist": .array(nt4WritePrefixAllowlist.map { .string($0) }),
            "requirePerEnableApproval": .bool(requirePerEnableApproval),
            "allowRestartRobotCode": .bool(allowRestartRobotCode),
            "allowRebootRoboRIO": .bool(allowRebootRoboRIO),
            "idleRevokeSeconds": .double(idleRevokeSeconds),
        ]
    }
}

// MARK: 策略

/// 一份生效中的策略：档位 + 护栏。值类型，AI 拿到的永远是快照。
public struct AIPolicy: Sendable, Equatable {
    /// 协议与 CLI 里永久不存在的方法名，各种写法都列上，测试逐一断言取不到。
    public static let permanentlyAbsentMethods = [
        "estop_reset", "estop.reset", "estop-reset", "estop reset", "reset_estop", "resetEstop",
        "policy_set", "policy.set", "policy-set", "policy set", "set_policy", "setPolicy",
    ]

    public var level: AIPermissionLevel
    public var guardrails: AIGuardrails

    public init(level: AIPermissionLevel = .off, guardrails: AIGuardrails? = nil) {
        self.level = level
        self.guardrails = guardrails ?? AIGuardrails.preset(for: level)
    }

    /// 某一档位的默认策略。
    public static func preset(_ level: AIPermissionLevel) -> AIPolicy { AIPolicy(level: level) }

    /// 进程启动后的状态：Off。
    public static let `default` = AIPolicy()

    /// 没有桌面宿主时 CLI 自用的固定策略：只读，且只认本机回环。没有任何命令行开关能放宽它。
    public static let headlessReadOnly = AIPolicy(level: .readOnly)

    public var json: AIJSON {
        return [
            "level": .string(level.rawValue),
            "levelSummary": .string(level.summary),
            "guardrails": guardrails.json,
            "allows": [
                "attach": .bool(evaluate(.attach).isAllowed),
                "read": .bool(evaluate(.read(.status)).isAllowed),
                "control": .bool(level != .off && level != .readOnly),
                "realRobot": .bool(level != .off && level != .simOnly && guardrails.allowRealRobot),
            ],
        ]
    }
}

// MARK: 动作与判定

/// 只读动作的类别。
public enum AIReadKind: String, Sendable, CaseIterable {
    case status
    case console
    case logs
}

/// AI 要访问的目标。`verifiedLoopback` 只能由内核的 verify 置为 true。
public struct AIPolicyTarget: Sendable, Equatable {
    public let host: String
    /// 配置目标、解析结果、已连接对端都核过且都是回环才为 true。没核过按 false 处理，也就是按真机对待。
    public let verifiedLoopback: Bool
    /// 目标本身不合格时的拒绝原因。
    public let rejection: AIDenial?

    /// 未核验的目标：只有主机名，按真机对待。
    public init(host: String) {
        self.host = host
        verifiedLoopback = false
        rejection = nil
    }

    init(host: String, verifiedLoopback: Bool, rejection: AIDenial?) {
        self.host = host
        self.verifiedLoopback = verifiedLoopback
        self.rejection = rejection
    }

    public var json: AIJSON {
        var object: [String: AIJSON] = ["host": .string(host), "verifiedLoopback": .bool(verifiedLoopback)]
        if let rejection { object["rejection"] = rejection.json }
        return .object(object)
    }

    /// 内核的目标核验。已经解析出地址、已经连上对端的那一步把结果交进来；还没发生的步骤传 nil。
    public static func verify(configuredHost: String, resolvedAddresses: [String]?, peerAddress: String?) -> AIPolicyTarget {
        if let denial = AIPolicy.targetDefect(configuredHost: configuredHost, resolvedAddresses: resolvedAddresses,
                                              peerAddress: peerAddress) {
            return AIPolicyTarget(host: configuredHost, verifiedLoopback: false, rejection: denial)
        }
        // 解析结果与对端地址缺任何一样都算没核过：只有三样都是回环才是已核实的回环目标
        let loopback = AIPolicy.isLoopbackHost(configuredHost)
            && (resolvedAddresses?.allSatisfy(AIPolicy.isLoopbackAddress) ?? false)
            && (peerAddress.map(AIPolicy.isLoopbackAddress) ?? false)
        return AIPolicyTarget(host: configuredHost, verifiedLoopback: loopback, rejection: nil)
    }
}

/// AI 能发起的全部动作。这里没有解除急停，也没有修改策略：那两件事不存在「申请」一说。
public enum AIAction: Sendable, Equatable {
    case attach
    case read(AIReadKind)
    case nt4Read(target: AIPolicyTarget)
    case enable(mode: AIRobotMode, target: AIPolicyTarget, duration: TimeInterval)
    case setMode(mode: AIRobotMode, target: AIPolicyTarget)
    case virtualInput(target: AIPolicyTarget)
    case nt4Write(topic: String, target: AIPolicyTarget)
    case restartRobotCode(target: AIPolicyTarget)
    case rebootRoboRIO(target: AIPolicyTarget)
    case practice(target: AIPolicyTarget)

    /// 协议与审计用的稳定名字。
    public var name: String {
        switch self {
        case .attach: return "attach"
        case .read(let kind): return "read.\(kind.rawValue)"
        case .nt4Read: return "nt4.read"
        case .enable: return "enable"
        case .setMode: return "mode.set"
        case .virtualInput: return "input.set"
        case .nt4Write: return "nt4.write"
        case .restartRobotCode: return "robot.restartCode"
        case .rebootRoboRIO: return "robot.reboot"
        case .practice: return "practice.start"
        }
    }
}

/// 需要人工审批的请求。Phase 1 只产生它，不消费它；审批队列在后续阶段接入。
public struct AIApprovalRequest: Sendable, Equatable {
    public var action: String
    public var target: String
    public var reason: String

    public init(action: String, target: String, reason: String) {
        self.action = action
        self.target = target
        self.reason = reason
    }
}

public enum AIPolicyDecision: Sendable, Equatable {
    case allowed
    case requiresApproval(AIApprovalRequest)
    case denied(AIDenial)

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }

    public var denial: AIDenial? {
        if case .denied(let denial) = self { return denial }
        return nil
    }
}

public extension AIPolicy {
    /// 回环主机名：`localhost`（不分大小写）、127.0.0.0/8 的 IPv4 字面量、`::1`。
    /// 子域伪装（`localhost.evil.example`）与其他名字都不算。
    /// 这一层只回答「是不是回环」；能不能拨过去是另一回事（NT4Client 目前只拨 IPv4，`::1` 报 ipv6_not_supported）。
    static func isLoopbackHost(_ host: String) -> Bool {
        let lowered = host.lowercased()
        if lowered == "localhost" || lowered == "::1" { return true }
        return isLoopbackAddress(host)
    }

    /// 回环地址：127.0.0.0/8 的 IPv4 字面量，以及 IPv6 回环 `::1`（带方括号的 `[::1]` 是同一个地址，一样认）。
    /// 只认规范写法：IPv4 各段不带前导零，IPv6 不认 `0:0:0:0:0:0:0:1` 这类展开写法，
    /// 也不认 `::ffff:127.0.0.1` 这种 IPv4 映射地址。前导零在系统解析器里可能按八进制读，
    /// 展开写法与映射地址这里没有解析器可对照，所以一律不算回环：当作没核实的目标，按真机对待。
    /// 解析走 SocketCompat 的纯 Swift 实现。
    static func isLoopbackAddress(_ address: String) -> Bool {
        if address == "::1" || address == "[::1]" { return true }
        guard let numeric = SocketCompat.parseIPv4(address), !hasLeadingZero(address) else { return false }
        return numeric >> 24 == 127
    }

    /// IPv4 字面量里有没有某一段以 0 开头而又不止一位（`01`）。
    private static func hasLeadingZero(_ address: String) -> Bool {
        address.split(separator: ".", omittingEmptySubsequences: false).contains { $0.count > 1 && $0.first == "0" }
    }

    /// 合法的 NT4 主题名：以 `/` 开头，不含控制字符与空白，长度有上限。
    static func isValidTopicName(_ topic: String) -> Bool {
        guard topic.hasPrefix("/"), topic.utf8.count <= 256 else { return false }
        return !topic.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" || ($0.asciiValue.map { $0 < 0x20 || $0 == 0x7F } ?? false) })
    }

    /// 目标本身不合格时的拒绝。合格返回 nil。
    fileprivate static func targetDefect(configuredHost: String, resolvedAddresses: [String]?,
                                         peerAddress: String?) -> AIDenial? {
        guard !configuredHost.isEmpty, configuredHost.utf8.count <= 253,
              !configuredHost.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) else {
            return AIDenial(code: .invalidArgument, reason: "invalid_host")
        }
        let configuredLoopback = isLoopbackHost(configuredHost)
        if let resolvedAddresses {
            if resolvedAddresses.isEmpty {
                return AIDenial(code: .deniedByPolicy, reason: "target_unresolvable", missing: "allowRealRobot")
            }
            // 名字写的是回环，解析出来却有非回环地址：直接拒绝
            if configuredLoopback, resolvedAddresses.contains(where: { !isLoopbackAddress($0) }) {
                return AIDenial(code: .deniedByPolicy, reason: "resolved_target_not_loopback", missing: "allowRealRobot")
            }
        }
        // 配置的是回环，连上的对端却不是：中间有人改了去向
        if let peerAddress, configuredLoopback, !isLoopbackAddress(peerAddress) {
            return AIDenial(code: .deniedByPolicy, reason: "peer_not_loopback", missing: "allowRealRobot")
        }
        return nil
    }

    /// 策略对某个动作的判定：放行、需要人工审批，或拒绝。
    func evaluate(_ action: AIAction) -> AIPolicyDecision {
        if let denial = denial(for: action) { return .denied(denial) }
        if let approval = approval(for: action) { return .requiresApproval(approval) }
        return .allowed
    }

    private func denial(for action: AIAction) -> AIDenial? {
        let off = AIDenial(code: .deniedByPolicy, reason: "ai_interface_off", missing: "level")
        switch action {
        case .attach, .read:
            return level == .off ? off : nil

        case .nt4Read(let target):
            if level == .off { return off }
            if let rejection = target.rejection { return rejection }
            return realRobotDenied(target)

        case .enable(let mode, let target, let duration):
            if let denial = controlPrerequisites(for: target) { return denial }
            if !guardrails.allowedModes.contains(mode) {
                return AIDenial(code: .deniedByPolicy, reason: "mode_not_allowed", missing: "allowedModes.\(mode.rawValue)")
            }
            guard duration.isFinite, duration > 0 else {
                return AIDenial(code: .invalidArgument, reason: "invalid_enable_duration")
            }
            if duration > guardrails.maxEnableDurationSeconds {
                return AIDenial(code: .exceededLimit, reason: "enable_duration_exceeds_limit", missing: "maxEnableDurationSeconds")
            }
            return nil

        case .setMode(let mode, let target):
            if let denial = controlPrerequisites(for: target) { return denial }
            if !guardrails.allowedModes.contains(mode) {
                return AIDenial(code: .deniedByPolicy, reason: "mode_not_allowed", missing: "allowedModes.\(mode.rawValue)")
            }
            return nil

        case .virtualInput(let target):
            if let denial = controlPrerequisites(for: target) { return denial }
            return guardrails.allowVirtualInput
                ? nil
                : AIDenial(code: .deniedByPolicy, reason: "virtual_input_not_allowed", missing: "allowVirtualInput")

        case .nt4Write(let topic, let target):
            if let denial = controlPrerequisites(for: target) { return denial }
            guard AIPolicy.isValidTopicName(topic) else {
                return AIDenial(code: .invalidArgument, reason: "invalid_topic")
            }
            guard guardrails.allowNT4Write else {
                return AIDenial(code: .deniedByPolicy, reason: "nt4_write_not_allowed", missing: "allowNT4Write")
            }
            let allowlist = guardrails.nt4WritePrefixAllowlist
            if !allowlist.isEmpty, !allowlist.contains(where: { topic.hasPrefix($0) }) {
                return AIDenial(code: .deniedByPolicy, reason: "nt4_topic_prefix_not_allowed", missing: "nt4WritePrefixAllowlist")
            }
            return nil

        case .restartRobotCode(let target):
            if let denial = controlPrerequisites(for: target) { return denial }
            return guardrails.allowRestartRobotCode
                ? nil
                : AIDenial(code: .deniedByPolicy, reason: "restart_robot_code_not_allowed", missing: "allowRestartRobotCode")

        case .rebootRoboRIO(let target):
            if let denial = controlPrerequisites(for: target) { return denial }
            return guardrails.allowRebootRoboRIO
                ? nil
                : AIDenial(code: .deniedByPolicy, reason: "reboot_roborio_not_allowed", missing: "allowRebootRoboRIO")

        case .practice(let target):
            if let denial = controlPrerequisites(for: target) { return denial }
            return guardrails.allowedModes.contains(.practice)
                ? nil
                : AIDenial(code: .deniedByPolicy, reason: "mode_not_allowed", missing: "allowedModes.practice")
        }
    }

    /// 控制类动作的共同前提：档位允许控制，目标允许被控制。
    private func controlPrerequisites(for target: AIPolicyTarget) -> AIDenial? {
        if level == .off { return AIDenial(code: .deniedByPolicy, reason: "ai_interface_off", missing: "level") }
        if level == .readOnly { return AIDenial(code: .deniedByPolicy, reason: "level_is_read_only", missing: "level") }
        if let rejection = target.rejection { return rejection }
        return realRobotDenied(target)
    }

    /// 目标不是已核实的回环时，按真机对待：Sim-Only 一律拒绝，其余档位要勾了「允许控制真机」才放行。
    private func realRobotDenied(_ target: AIPolicyTarget) -> AIDenial? {
        guard !target.verifiedLoopback else { return nil }
        if level == .simOnly { return AIDenial(code: .deniedByPolicy, reason: "sim_only_forces_loopback", missing: "simOnly") }
        if !guardrails.allowRealRobot {
            return AIDenial(code: .deniedByPolicy, reason: "real_robot_not_allowed", missing: "allowRealRobot")
        }
        return nil
    }

    /// 真机动作什么时候需要人工审批。回环目标不需要。
    private func approval(for action: AIAction) -> AIApprovalRequest? {
        let target: AIPolicyTarget
        let name: String
        switch action {
        case .enable(_, let actionTarget, _): target = actionTarget; name = "enable"
        case .setMode(_, let actionTarget): target = actionTarget; name = "mode.set"
        case .virtualInput(let actionTarget): target = actionTarget; name = "input.set"
        case .nt4Write(_, let actionTarget): target = actionTarget; name = "nt4.write"
        case .restartRobotCode(let actionTarget): target = actionTarget; name = "robot.restartCode"
        case .rebootRoboRIO(let actionTarget): target = actionTarget; name = "robot.reboot"
        case .practice(let actionTarget): target = actionTarget; name = "practice.start"
        case .attach, .read, .nt4Read: return nil
        }
        guard !target.verifiedLoopback else { return nil }
        if case .enable = action, guardrails.requirePerEnableApproval {
            return AIApprovalRequest(action: name, target: target.host, reason: "per_enable_approval")
        }
        if level == .askBeforeAct {
            return AIApprovalRequest(action: name, target: target.host, reason: "ask_before_act")
        }
        return nil
    }

    // MARK: 限幅

    /// 限幅本身的合法化：NaN 与无穷大归零，其余截到 0...1。
    static func clampMagnitude(_ magnitude: Double) -> Double {
        guard magnitude.isFinite else { return 0 }
        return min(max(magnitude, 0), AIGuardrails.maximumStickMagnitude)
    }

    /// 虚拟手柄轴值硬裁剪：NaN 与正负无穷大归零，其余截到 ±magnitude。-0 也归成 0。
    static func clampAxis(_ value: Double, magnitude: Double) -> Double {
        let limit = clampMagnitude(magnitude)
        guard value.isFinite else { return 0 }
        let clamped = min(max(value, -limit), limit)
        return clamped == 0 ? 0 : clamped
    }

    func clampAxis(_ value: Double) -> Double {
        AIPolicy.clampAxis(value, magnitude: guardrails.maxStickMagnitude)
    }
}

// MARK: 人工更新策略

/// 一次策略更新放宽了什么、收紧了什么。字段名与护栏同名，档位变化记为 `level`。
public struct AIPolicyChange: Sendable, Equatable {
    public let relaxed: [String]
    public let tightened: [String]

    public var isRelaxation: Bool { !relaxed.isEmpty }
    public var isTightening: Bool { !tightened.isEmpty }
}

/// 收紧策略后宿主必须立刻做的事。
public enum AIPolicyRequiredAction: String, Sendable, CaseIterable {
    /// 立即同步失能（对齐 ADR-0015 的 sendDisableNow）
    case disableImmediately
    /// 撤销全部使能租约
    case revokeLeases
    /// 全部虚拟手柄输入归零
    case zeroVirtualInputs
}

public enum AIPolicyChangeEffect: Sendable, Equatable {
    case applied(requiredActions: [AIPolicyRequiredAction])
    case rejected(AIDenial)
}

public extension AIPolicy {
    static func compare(from current: AIPolicy, to proposed: AIPolicy) -> AIPolicyChange {
        var relaxed: [String] = []
        var tightened: [String] = []
        func note(_ name: String, relaxed isRelaxed: Bool, tightened isTightened: Bool) {
            if isRelaxed { relaxed.append(name) }
            if isTightened { tightened.append(name) }
        }
        if proposed.level != current.level {
            note("level", relaxed: proposed.level > current.level, tightened: proposed.level < current.level)
        }
        let a = current.guardrails
        let b = proposed.guardrails
        note("allowRealRobot", relaxed: b.allowRealRobot && !a.allowRealRobot, tightened: a.allowRealRobot && !b.allowRealRobot)
        note("maxEnableDurationSeconds", relaxed: b.maxEnableDurationSeconds > a.maxEnableDurationSeconds,
             tightened: b.maxEnableDurationSeconds < a.maxEnableDurationSeconds)
        note("leaseIntervalSeconds", relaxed: b.leaseIntervalSeconds > a.leaseIntervalSeconds,
             tightened: b.leaseIntervalSeconds < a.leaseIntervalSeconds)
        note("maxStickMagnitude", relaxed: b.maxStickMagnitude > a.maxStickMagnitude,
             tightened: b.maxStickMagnitude < a.maxStickMagnitude)
        note("allowedModes", relaxed: !b.allowedModes.isSubset(of: a.allowedModes),
             tightened: !a.allowedModes.isSubset(of: b.allowedModes))
        note("allowVirtualInput", relaxed: b.allowVirtualInput && !a.allowVirtualInput,
             tightened: a.allowVirtualInput && !b.allowVirtualInput)
        note("allowNT4Write", relaxed: b.allowNT4Write && !a.allowNT4Write, tightened: a.allowNT4Write && !b.allowNT4Write)
        // 白名单留空表示不限主题：从「不限」到「有限」是收紧，反过来才是放宽
        let prefixes = AIGuardrails.prefixChange(from: a.nt4WritePrefixAllowlist, to: b.nt4WritePrefixAllowlist)
        note("nt4WritePrefixAllowlist", relaxed: prefixes.relaxed, tightened: prefixes.tightened)
        note("requirePerEnableApproval", relaxed: a.requirePerEnableApproval && !b.requirePerEnableApproval,
             tightened: b.requirePerEnableApproval && !a.requirePerEnableApproval)
        note("allowRestartRobotCode", relaxed: b.allowRestartRobotCode && !a.allowRestartRobotCode,
             tightened: a.allowRestartRobotCode && !b.allowRestartRobotCode)
        note("allowRebootRoboRIO", relaxed: b.allowRebootRoboRIO && !a.allowRebootRoboRIO,
             tightened: a.allowRebootRoboRIO && !b.allowRebootRoboRIO)
        note("idleRevokeSeconds", relaxed: b.idleRevokeSeconds > a.idleRevokeSeconds,
             tightened: b.idleRevokeSeconds < a.idleRevokeSeconds)
        return AIPolicyChange(relaxed: relaxed.sorted(), tightened: tightened.sorted())
    }

    /// 人工更新策略的唯一规则入口。
    ///
    /// - 放宽：只要有一项放宽就要求机器人处于失能状态，否则拒绝，原策略保持不变。
    /// - 收紧：随时生效。正在使能时带回「立即同步失能」，无论是否在使能都撤销租约并清零虚拟输入。
    /// - 既放宽又收紧的混合改动按放宽处理。
    static func validateHumanUpdate(from current: AIPolicy, to proposed: AIPolicy, controlActive: Bool) -> AIPolicyChangeEffect {
        let change = compare(from: current, to: proposed)
        if change.isRelaxation, controlActive {
            return .rejected(AIDenial(code: .deniedByPolicy, reason: "policy_relaxation_requires_disabled",
                                      missing: "robotDisabled"))
        }
        if change.isTightening {
            let actions: [AIPolicyRequiredAction] = controlActive
                ? [.disableImmediately, .revokeLeases, .zeroVirtualInputs]
                : [.revokeLeases, .zeroVirtualInputs]
            return .applied(requiredActions: actions)
        }
        return .applied(requiredActions: [])
    }
}

/// 生效策略的唯一持有者。AI 侧只能读快照与请求判定；改策略只有 humanUpdate 一个入口，
/// 它只给宿主的人工界面（或无头模式下人维护的只读策略文件加载器）调用。
public final class AIPolicyAuthority: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AIPolicy

    public init(policy: AIPolicy = AIPolicy()) {
        stored = policy
    }

    public var current: AIPolicy {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    public func evaluate(_ action: AIAction) -> AIPolicyDecision {
        lock.lock()
        defer { lock.unlock() }
        return stored.evaluate(action)
    }

    /// 人工更新。controlActive 为真表示机器人此刻由 AI 使能中（或持有租约）。
    public func humanUpdate(to proposed: AIPolicy, controlActive: Bool) -> AIPolicyChangeEffect {
        lock.lock()
        defer { lock.unlock() }
        switch AIPolicy.validateHumanUpdate(from: stored, to: proposed, controlActive: controlActive) {
        case .rejected(let denial):
            return .rejected(denial)
        case .applied(let actions):
            stored = proposed
            return .applied(requiredActions: actions)
        }
    }
}
