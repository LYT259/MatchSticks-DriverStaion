import Foundation
import SwiftUI
import DSCore

// MARK: - AI 控制与权限界面类型化状态（严格按 ADR-0025 解码，不可信文本只作纯文本呈现）

enum AIArbitrationMode: String, Equatable, Sendable {
    case physical
    case virtual
    case neutral

    var title: String {
        switch self {
        case .physical: return tr("实体手柄优先接管")
        case .virtual: return tr("AI 虚拟输入生效中")
        case .neutral: return tr("中立（无虚拟输出）")
        }
    }

    var detail: String {
        switch self {
        case .physical: return tr("检测到实体手柄活动，已立即接管并清零 AI 虚拟输入。")
        case .virtual: return tr("当前在控制帧副本中叠加经服务端限幅的 AI 虚拟输入。")
        case .neutral: return tr("全部 6 个虚拟手柄槽位保持中立，仅转发实体手柄或空槽。")
        }
    }

    var symbol: String {
        switch self {
        case .physical: return "gamecontroller.fill"
        case .virtual: return "cpu.fill"
        case .neutral: return "circle.dashed"
        }
    }
}

struct AILeaseSummaryEntry: Equatable, Sendable {
    var id: Int64
    var mode: String
    var target: String
    var requestedDuration: Double
    var startedAt: Double
    var renewalDeadline: Double
    var hardStopAt: Double
}

struct AISessionEntry: Identifiable, Equatable, Sendable {
    var id: String
    var clientName: String
    var truncated: Bool
    var originalByteCount: Int64
}

struct AIPendingApprovalEntry: Identifiable, Equatable, Sendable {
    var id: String
    var session: String
    var method: String
    var target: String
    var leaseID: Int64?
    var paramsJSON: AIJSON
    var paramsText: String
    var secondsRemaining: Double
    var untrusted: Bool

    var actionTitle: String {
        switch method {
        case "enable": return tr("使能机器人")
        case "mode.set": return tr("切换模式")
        case "input.set": return tr("发送虚拟输入")
        case "nt.set": return tr("写入 NT4 参数")
        default: return method
        }
    }

    var summaryLine: String {
        switch method {
        case "enable":
            let mode = paramsJSON["mode"].stringValue ?? "teleop"
            let duration = paramsJSON["duration"].doubleValue.map { String(format: "%.1f s", $0) } ?? "—"
            return tr("模式：%@ · 时长上限：%@", AIControlStrings.modeName(raw: mode), duration)
        case "mode.set":
            let mode = paramsJSON["mode"].stringValue ?? "—"
            return tr("目标模式：%@", AIControlStrings.modeName(raw: mode))
        case "input.set":
            let slot = paramsJSON["slot"].intValue ?? 0
            let axesCount = paramsJSON["axes"].arrayValue?.count ?? 0
            return tr("槽位 %d · %d 个轴", Int(slot), axesCount)
        case "nt.set":
            let topic = paramsJSON["topic"].stringValue ?? "—"
            let type = paramsJSON["type"].stringValue ?? "—"
            return tr("主题：%@（%@）", topic, type)
        default:
            return method
        }
    }
}

struct AIInputSample: Equatable, Sendable {
    var axes: [Double]
    var buttonsHex: String
    var povs: [Int32]

    var formattedAxes: String {
        guard !axes.isEmpty else { return "—" }
        return axes.map { String(format: "%+.3f", $0) }.joined(separator: ", ")
    }

    var formattedButtons: String {
        buttonsHex.isEmpty || buttonsHex == "0" ? "0x0" : "0x\(buttonsHex.uppercased())"
    }

    var formattedPOVs: String {
        guard !povs.isEmpty else { return "—" }
        return povs.map { $0 < 0 ? "—" : "\($0)°" }.joined(separator: ", ")
    }

    static func decode(_ json: AIJSON) -> AIInputSample? {
        guard let object = json.objectValue else { return nil }
        let axes = object["axes"]?.arrayValue?.compactMap(\.doubleValue) ?? []
        let buttons = object["buttons"]?.stringValue ?? "0"
        let povs = object["povs"]?.arrayValue?.compactMap { $0.intValue.map { Int32(clamping: $0) } } ?? []
        return AIInputSample(axes: axes, buttonsHex: buttons, povs: povs)
    }
}

struct AIVirtualSlotEntry: Identifiable, Equatable, Sendable {
    var slot: Int
    var sample: AIInputSample
    var id: Int { slot }
}

struct AIInputHistoryEntry: Identifiable, Equatable, Sendable {
    var id: Int64
    var slot: Int
    var session: String
    var requested: AIInputSample
    var applied: AIInputSample
    var sent: AIInputSample?

    var wasClamped: Bool {
        guard requested.axes.count == applied.axes.count else { return true }
        return zip(requested.axes, applied.axes).contains { abs($0 - $1) > 1e-6 }
    }
}

struct AINTWriteEntry: Identifiable, Equatable, Sendable {
    var id: Int
    var session: String
    var topic: String
    var topicTruncated: Bool
    var beforeText: String?
    var afterText: String
    var untrusted: Bool
}

struct AISafetyStatus: Equatable, Sendable {
    var enabled = false
    var connected = false
    var mode: NIMode = .teleoperated
    var estop = false
    var remoteEstop = false
    var watchdogHealthy = true
    var globalStopReady = false
    var monitored = false
    var loopback = false
    var paused = false
}

struct AIControlSnapshot: Equatable, Sendable {
    var policy: AIPolicy = .default
    var configuredLevel: AIPermissionLevel = .off
    var effectiveLevel: AIPermissionLevel = .off
    var idleDowngraded = false
    var activeLease: AILeaseSummaryEntry?
    var leaseSecondsRemaining: Double?
    var hardStopSecondsRemaining: Double?
    var idleSecondsRemaining: Double?
    var breakerCoolingSecondsRemaining: Double?
    var breakerRejectionsInWindow = 0
    var paused = false
    var listening = false
    var sessions: [AISessionEntry] = []
    var owner: String?
    var target: String?
    var lastCommand: String?
    var lastStop: String?
    var pendingApprovals: [AIPendingApprovalEntry] = []
    var safety = AISafetyStatus()
    var arbitration: AIArbitrationMode = .neutral
    var virtualInputNeutral = true
    var activeVirtualSlots: [AIVirtualSlotEntry] = []
    var inputHistory: [AIInputHistoryEntry] = []
    var ntWrites: [AINTWriteEntry] = []

    static let initial = AIControlSnapshot()

    /// 当前真实在走的空闲自动撤权倒计时（#397）。
    /// 后端在 `lease == nil && !idleDowngraded && policy.level > timing.idleRevokeTarget` 时才下发该字段，
    /// 不再写死 `configuredLevel > .readOnly` 以支持自定义 `idleRevokeTarget == .off` 的 Read-Only 档；
    /// 同时兼容旧快照可能携带的多余数值：Off 档、已闲置降级或持有租约时不展示也不计入活动计时器。
    var activeIdleSecondsRemaining: Double? {
        guard activeLease == nil,
              !idleDowngraded,
              configuredLevel != .off,
              effectiveLevel != .off,
              let remaining = idleSecondsRemaining,
              remaining.isFinite,
              remaining >= 0 else {
            return nil
        }
        return remaining
    }

    /// 当前真实处于冷却中的熔断倒计时（> 0 秒）。
    var activeBreakerCoolingSecondsRemaining: Double? {
        guard let cooling = breakerCoolingSecondsRemaining,
              cooling.isFinite,
              cooling > 0 else {
            return nil
        }
        return cooling
    }

    var hasActiveCountdown: Bool {
        activeLease != nil
            || !pendingApprovals.isEmpty
            || activeBreakerCoolingSecondsRemaining != nil
            || activeIdleSecondsRemaining != nil
    }

    static func decode(_ json: AIJSON) -> AIControlSnapshot {
        var result = AIControlSnapshot()
        if case .success(let decodedPolicy) = AIPolicyFile.decode(json["policy"]) {
            result.policy = decodedPolicy
        } else if let rawLevel = json["policy"]["level"].stringValue,
                  let level = AIPermissionLevel(rawValue: rawLevel) {
            result.policy = AIPolicy(level: level, guardrails: decodeGuardrails(json["policy"]["guardrails"], fallback: level))
        }
        let leaseObj = json["lease"]
        result.configuredLevel = leaseObj["configuredLevel"].stringValue.flatMap(AIPermissionLevel.init(rawValue:))
            ?? result.policy.level
        result.effectiveLevel = leaseObj["effectiveLevel"].stringValue.flatMap(AIPermissionLevel.init(rawValue:))
            ?? result.policy.level
        result.idleDowngraded = leaseObj["idleDowngraded"].boolValue ?? false
        result.breakerRejectionsInWindow = Int(leaseObj["breakerRejectionsInWindow"].intValue ?? 0)
        result.leaseSecondsRemaining = leaseObj["leaseSecondsRemaining"].doubleValue
        result.hardStopSecondsRemaining = leaseObj["hardStopSecondsRemaining"].doubleValue
        result.idleSecondsRemaining = leaseObj["idleSecondsRemaining"].doubleValue
        result.breakerCoolingSecondsRemaining = leaseObj["breakerCoolingSecondsRemaining"].doubleValue

        let activeLeaseJSON = leaseObj["activeLease"]
        if let id = activeLeaseJSON["id"].intValue {
            result.activeLease = AILeaseSummaryEntry(
                id: id,
                mode: activeLeaseJSON["mode"].stringValue ?? "teleop",
                target: activeLeaseJSON["target"].stringValue ?? "",
                requestedDuration: activeLeaseJSON["requestedDuration"].doubleValue ?? 0,
                startedAt: activeLeaseJSON["startedAt"].doubleValue ?? 0,
                renewalDeadline: activeLeaseJSON["renewalDeadline"].doubleValue ?? 0,
                hardStopAt: activeLeaseJSON["hardStopAt"].doubleValue ?? 0
            )
        }

        result.paused = json["paused"].boolValue ?? false
        result.listening = json["listening"].boolValue ?? false
        result.owner = json["owner"].stringValue
        result.target = json["target"].stringValue
        result.lastCommand = json["lastCommand"].stringValue
        result.lastStop = json["lastStop"].stringValue

        result.sessions = (json["sessions"].arrayValue ?? []).compactMap { item in
            guard let id = item["id"].stringValue else { return nil }
            let client = item["client"]
            let text = client["text"].stringValue ?? client.stringValue ?? ""
            let truncated = client["truncated"].boolValue ?? false
            let originalBytes = client["originalByteCount"].intValue ?? Int64(text.utf8.count)
            return AISessionEntry(id: id, clientName: text, truncated: truncated, originalByteCount: originalBytes)
        }

        result.pendingApprovals = (json["pending"].arrayValue ?? []).compactMap { item in
            guard let id = item["id"].stringValue else { return nil }
            let req = item["request"]
            let params = req["params"]
            return AIPendingApprovalEntry(
                id: id,
                session: req["session"].stringValue ?? "",
                method: req["method"].stringValue ?? "",
                target: req["target"].stringValue ?? "",
                leaseID: req["leaseId"].intValue,
                paramsJSON: params,
                paramsText: params.description,
                secondsRemaining: max(0, item["secondsRemaining"].doubleValue ?? 0),
                untrusted: item["untrusted"].boolValue ?? true
            )
        }

        let safetyObj = json["safety"]
        result.safety = AISafetyStatus(
            enabled: safetyObj["enabled"].boolValue ?? false,
            connected: safetyObj["connected"].boolValue ?? false,
            mode: safetyObj["mode"].intValue.flatMap { NIMode(rawValue: UInt8(clamping: $0)) } ?? .teleoperated,
            estop: safetyObj["estop"].boolValue ?? false,
            remoteEstop: safetyObj["remoteEstop"].boolValue ?? false,
            watchdogHealthy: safetyObj["watchdogHealthy"].boolValue ?? true,
            globalStopReady: safetyObj["globalStopReady"].boolValue ?? false,
            monitored: safetyObj["monitored"].boolValue ?? false,
            loopback: safetyObj["loopback"].boolValue ?? false,
            paused: safetyObj["paused"].boolValue ?? result.paused
        )

        result.arbitration = json["arbitration"].stringValue.flatMap(AIArbitrationMode.init(rawValue:)) ?? .neutral
        let vi = json["virtualInput"]
        result.virtualInputNeutral = vi["neutral"].boolValue ?? true
        result.activeVirtualSlots = (vi["activeSlots"].arrayValue ?? []).compactMap { item in
            guard let slot = item["slot"].intValue, let sample = AIInputSample.decode(item) else { return nil }
            return AIVirtualSlotEntry(slot: Int(slot), sample: sample)
        }

        result.inputHistory = (json["inputHistory"].arrayValue ?? []).compactMap { item in
            guard let id = item["id"].intValue,
                  let slot = item["slot"].intValue,
                  let requested = AIInputSample.decode(item["requested"]),
                  let applied = AIInputSample.decode(item["applied"]) else { return nil }
            return AIInputHistoryEntry(
                id: id,
                slot: Int(slot),
                session: item["session"].stringValue ?? "",
                requested: requested,
                applied: applied,
                sent: AIInputSample.decode(item["sent"])
            )
        }

        result.ntWrites = (json["ntWrites"].arrayValue ?? []).enumerated().map { index, item in
            let topicObj = item["topic"]
            let topicText = topicObj["text"].stringValue ?? topicObj.stringValue ?? ""
            let truncated = topicObj["truncated"].boolValue ?? false
            let before = item["before"]
            let beforeText: String? = before.isNull ? nil : formatNTValue(before)
            let afterText = formatNTValue(item["after"])
            return AINTWriteEntry(
                id: index,
                session: item["session"].stringValue ?? "",
                topic: topicText,
                topicTruncated: truncated,
                beforeText: beforeText,
                afterText: afterText,
                untrusted: item["untrusted"].boolValue ?? true
            )
        }

        return result
    }

    private static func decodeGuardrails(_ json: AIJSON, fallback level: AIPermissionLevel) -> AIGuardrails {
        var g = AIGuardrails.preset(for: level)
        if let v = json["allowRealRobot"].boolValue { g.allowRealRobot = v }
        if let v = json["maxEnableDurationSeconds"].doubleValue { g.maxEnableDurationSeconds = v }
        if let v = json["leaseIntervalSeconds"].doubleValue { g.leaseIntervalSeconds = v }
        if let v = json["maxStickMagnitude"].doubleValue { g.maxStickMagnitude = v }
        if let modes = json["allowedModes"].arrayValue {
            g.allowedModes = Set(modes.compactMap { $0.stringValue.flatMap(AIRobotMode.init(rawValue:)) })
        }
        if let v = json["allowVirtualInput"].boolValue { g.allowVirtualInput = v }
        if let v = json["allowNT4Write"].boolValue { g.allowNT4Write = v }
        if let prefixes = json["nt4WritePrefixAllowlist"].arrayValue {
            g.nt4WritePrefixAllowlist = prefixes.compactMap(\.stringValue)
        }
        if let v = json["requirePerEnableApproval"].boolValue { g.requirePerEnableApproval = v }
        if let v = json["allowRestartRobotCode"].boolValue { g.allowRestartRobotCode = v }
        if let v = json["allowRebootRoboRIO"].boolValue { g.allowRebootRoboRIO = v }
        if let v = json["idleRevokeSeconds"].doubleValue { g.idleRevokeSeconds = v }
        return g
    }

    static func formatNTValue(_ json: AIJSON) -> String {
        guard !json.isNull else { return "—" }
        if let obj = json.objectValue {
            if obj["truncated"]?.boolValue == true, let preview = obj["preview"]?.stringValue {
                return preview
            }
            if let type = obj["type"]?.stringValue, let value = obj["value"] {
                if let text = value["text"].stringValue {
                    return "\(type): \(text)"
                }
                return "\(type): \(value.description)"
            }
            if let text = obj["text"]?.stringValue {
                return text
            }
        }
        return json.description
    }
}

// MARK: - 审计日志分页与 CLI 健康报告

struct AIAuditEntry: Identifiable, Equatable, Sendable {
    struct RowID: Hashable, Sendable {
        var seq: Int64
        var occurrence: Int
    }

    var seq: Int64
    var occurrence: Int = 0
    var time: Date
    var session: String
    var action: String
    var paramsText: String
    var decision: AIAuditDecision
    var errorCode: String?
    var reason: String?
    /// 原始记录规范 JSON 文本（与 `desktopPage(export: true)` 逐行输出一致），用于同序号与全字段导出核验。
    var canonicalLine: String? = nil

    var id: RowID { RowID(seq: seq, occurrence: occurrence) }

    static func decode(_ json: AIJSON, occurrence: Int = 0) -> AIAuditEntry? {
        guard let seq = json["seq"].intValue,
              let action = json["action"].stringValue,
              let decisionRaw = json["decision"].stringValue,
              let decision = AIAuditDecision(rawValue: decisionRaw) else { return nil }
        let seconds = json["time"].doubleValue ?? 0
        let params = json["params"]
        return AIAuditEntry(
            seq: seq,
            occurrence: occurrence,
            time: Date(timeIntervalSince1970: seconds),
            session: json["session"].stringValue ?? "-",
            action: action,
            paramsText: params.isNull ? "" : params.description,
            decision: decision,
            errorCode: json["errorCode"].stringValue,
            reason: json["reason"].stringValue,
            canonicalLine: json.description
        )
    }

    func matchesExported(_ expected: AIAuditEntry) -> Bool {
        guard seq == expected.seq,
              occurrence == expected.occurrence,
              session == expected.session,
              action == expected.action,
              paramsText == expected.paramsText,
              decision == expected.decision,
              errorCode == expected.errorCode,
              reason == expected.reason,
              abs(time.timeIntervalSince1970 - expected.time.timeIntervalSince1970) <= 0.0005 else {
            return false
        }
        if let actualCanonical = canonicalLine, let expectedCanonical = expected.canonicalLine {
            return actualCanonical == expectedCanonical
        }
        return true
    }
}

struct AIAuditPageResult: Equatable, Sendable {
    var records: [AIAuditEntry] = []
    var nextBefore: Int64?
    var hasAuditLog = false
    var errorMessage: String?

    static func decodePage(_ json: AIJSON) -> AIAuditPageResult {
        var seenCounts: [Int64: Int] = [:]
        let records: [AIAuditEntry] = (json["records"].arrayValue ?? []).compactMap { item in
            guard let seq = item["seq"].intValue else { return nil }
            let occurrence = seenCounts[seq, default: 0]
            guard let entry = AIAuditEntry.decode(item, occurrence: occurrence) else { return nil }
            seenCounts[seq] = occurrence + 1
            return entry
        }
        return AIAuditPageResult(
            records: records,
            nextBefore: json["nextBefore"].intValue,
            hasAuditLog: true,
            errorMessage: nil
        )
    }
}

struct AIAuditExportPayload: Equatable, Sendable {
    var jsonl: String
    var recordCount: Int
    var nextBefore: Int64?
    var request: AIAuditPageExport.Request
}

/// 审计日志当前展示页的锚定导出规划与一致性核验（#348，不改动底层 `desktopPage` 分页契约）。
enum AIAuditPageExport {
    static let validLimitRange = 1...100

    struct Request: Equatable, Sendable {
        var before: Int64?
        var limit: Int
    }

    /// 根据当前界面实际展示的记录计算合法的 `desktopPage` 锚定参数：
    /// - 上界游标 `before` 取首条 `seq + 1`（排除后续新写入），处理 `Int64.max`（只能用 `nil`）与非正序号下界（取最小合法游标 `1`）；
    /// - 请求页长 `limit` 取末段同序号分组起始下标 `+ 1`，兼容 #368 旧日志同序号补齐超出请求页长甚至超过 100 条的情况，始终保持在 `1...100` 合法范围内。
    static func plan(for page: AIAuditPageResult) -> Result<Request, AIUserMessageError> {
        if let error = page.errorMessage, !error.isEmpty {
            return .failure(.init(message: tr("当前页审计日志加载失败，无法导出，请刷新后重试。")))
        }
        let records = page.records
        guard !records.isEmpty else {
            if !page.hasAuditLog {
                return .failure(.init(message: tr("尚未生成审计日志，暂无可导出内容。")))
            }
            return .failure(.init(message: tr("当前页没有可导出的审计记录。")))
        }
        guard zip(records, records.dropFirst()).allSatisfy({ $0.seq >= $1.seq }) else {
            return .failure(.init(message: tr("当前展示的审计记录顺序异常，已阻止导出；请刷新后重试。")))
        }

        let topSeq = records[0].seq
        let anchorBefore: Int64?
        if topSeq == Int64.max {
            anchorBefore = nil
        } else if topSeq < 0 {
            anchorBefore = 1
        } else {
            anchorBefore = topSeq + 1
        }

        let tailSeq = records[records.count - 1].seq
        let firstTailIndex = records.firstIndex(where: { $0.seq == tailSeq }) ?? 0
        let requiredLimit = firstTailIndex + 1
        guard validLimitRange.contains(requiredLimit) else {
            return .failure(.init(message: tr("当前页记录超出单页导出范围，请刷新后重试。")))
        }

        return .success(Request(before: anchorBefore, limit: requiredLimit))
    }

    static func parseExportedJSONL(_ jsonl: String) -> [AIAuditEntry]? {
        if jsonl.isEmpty { return [] }
        var rawLines = jsonl.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if jsonl.hasSuffix("\n"), rawLines.last == "" {
            rawLines.removeLast()
        }
        var seenCounts: [Int64: Int] = [:]
        var entries: [AIAuditEntry] = []
        entries.reserveCapacity(rawLines.count)
        for line in rawLines {
            guard !line.isEmpty,
                  let parsed = try? AIJSON.decode(line),
                  let object = parsed.objectValue,
                  let seq = object["seq"]?.intValue,
                  object["time"]?.doubleValue != nil,
                  object["session"]?.stringValue != nil,
                  object["action"]?.stringValue != nil,
                  object["decision"]?.stringValue != nil,
                  object["params"] != nil else {
                return nil
            }
            let occurrence = seenCounts[seq, default: 0]
            guard let entry = AIAuditEntry.decode(parsed, occurrence: occurrence) else {
                return nil
            }
            seenCounts[seq] = occurrence + 1
            entries.append(entry)
        }
        return entries
    }

    static func verify(jsonl: String, matches expected: [AIAuditEntry]) -> Result<Void, AIUserMessageError> {
        guard let exported = parseExportedJSONL(jsonl) else {
            return .failure(.init(message: tr("导出的审计日志格式无效，已阻止保存；请刷新后重试。")))
        }
        guard exported.count == expected.count else {
            return .failure(.init(message: tr("当前展示的审计日志已因轮转或并发写入发生变化，已阻止导出；请刷新后重试。")))
        }
        for (actual, target) in zip(exported, expected) where !actual.matchesExported(target) {
            return .failure(.init(message: tr("当前展示的审计日志已因轮转或并发写入发生变化，已阻止导出；请刷新后重试。")))
        }
        return .success(())
    }
}

struct AIAuditPaginationState: Equatable, Sendable {
    static let allowedPageSizes = [20, 50, 100]

    var pageSize: Int = 50
    var cursorStack: [Int64?] = [nil]
    var exportMessage: String? = nil
    var exportIsError = false

    var pageNumber: Int { cursorStack.count }
    var currentCursor: Int64? { cursorStack.last ?? nil }
    var canGoPrevious: Bool { cursorStack.count > 1 }

    mutating func resetToFirstPage() -> AIAuditPageExport.Request {
        cursorStack = [nil]
        clearExportStatus()
        return AIAuditPageExport.Request(before: nil, limit: pageSize)
    }

    mutating func selectPageSize(_ newSize: Int) -> AIAuditPageExport.Request {
        pageSize = max(AIAuditPageExport.validLimitRange.lowerBound,
                       min(AIAuditPageExport.validLimitRange.upperBound, newSize))
        return resetToFirstPage()
    }

    mutating func stepPrevious() -> AIAuditPageExport.Request? {
        guard cursorStack.count > 1 else { return nil }
        cursorStack.removeLast()
        clearExportStatus()
        return AIAuditPageExport.Request(before: currentCursor, limit: pageSize)
    }

    mutating func stepNext(from page: AIAuditPageResult) -> AIAuditPageExport.Request? {
        guard page.errorMessage == nil, let next = page.nextBefore else { return nil }
        cursorStack.append(next)
        clearExportStatus()
        return AIAuditPageExport.Request(before: next, limit: pageSize)
    }

    mutating func setExportStatus(message: String?, isError: Bool) {
        exportMessage = message
        exportIsError = isError
    }

    mutating func clearExportStatus() {
        exportMessage = nil
        exportIsError = false
    }
}

struct AICLIHealthReport: Equatable, Sendable {
    /// nil 表示只读健康检查因路径异常提前中断、尚未取得随包二进制结论（兼容 #276 修复前后端）。
    var binaryAvailable: Bool? = nil
    var installed = false
    var onPath = false
    var shadowed = false
    var healthy = false
    var listening = false
    var tokenReady = false
    var authenticatedSessions = 0
    /// 路径级异常（如旧符号链接、同名普通文件或权限过宽的目录；兼容 #276 修复前后两种后端形态）。
    var pathIssueReason: String?

    static func decode(_ json: AIJSON, listening: Bool, tokenReady: Bool, authenticatedSessions: Int,
                       pathIssueReason: String? = nil) -> AICLIHealthReport {
        let backendIssue = json["pathIssue"].stringValue
            ?? json["pathReason"].stringValue
            ?? json["error"]["reason"].stringValue
            ?? pathIssueReason
        let isHealthy = (json["healthy"].boolValue ?? false) && backendIssue == nil
        return AICLIHealthReport(
            binaryAvailable: json["binaryAvailable"].boolValue,
            installed: json["installed"].boolValue ?? false,
            onPath: json["onPath"].boolValue ?? false,
            shadowed: json["shadowed"].boolValue ?? false,
            healthy: isHealthy,
            listening: json["listening"].boolValue ?? listening,
            tokenReady: json["tokenReady"].boolValue ?? (listening && tokenReady),
            authenticatedSessions: Int(json["authenticatedSessions"].intValue ?? Int64(authenticatedSessions)),
            pathIssueReason: backendIssue
        )
    }
}

struct AIUserMessageError: Error, Equatable, Sendable {
    let message: String
}

// MARK: - 策略编辑草稿（需明确人工提交，严格守住 ADR-0025 上限）

struct AIPolicyDraft: Equatable, Sendable {
    /// ADR-0025 当前阶段允许选择的档位上限；Bench-Tuning 与 Full-Access 仅展示锁定说明，不可提交。
    static let desktopAllowedLevels: [AIPermissionLevel] = [.off, .readOnly, .simOnly, .askBeforeAct]
    /// ADR-0025 当前桌面控制子集支持的模式；Practice 锁定不可选。
    static let desktopAllowedModes: [AIRobotMode] = [.teleop, .autonomous, .test]

    var level: AIPermissionLevel = .off
    var maxEnableDurationText = "0"
    var leaseIntervalText = "1"
    var maxStickPercent: Double = 0
    var idleRevokeText = "600"
    var allowedModes: Set<AIRobotMode> = []
    var allowVirtualInput = false
    var allowNT4Write = false
    var nt4PrefixesText = ""
    var requirePerEnableApproval = true

    init(policy: AIPolicy = .default) {
        load(from: policy)
    }

    mutating func load(from policy: AIPolicy) {
        level = min(policy.level, .askBeforeAct)
        let g = policy.guardrails
        maxEnableDurationText = Self.formatNumber(g.maxEnableDurationSeconds)
        leaseIntervalText = Self.formatNumber(g.leaseIntervalSeconds)
        maxStickPercent = (g.maxStickMagnitude * 100).rounded()
        idleRevokeText = Self.formatNumber(g.idleRevokeSeconds)
        allowedModes = g.allowedModes.intersection(Self.desktopAllowedModes)
        allowVirtualInput = g.allowVirtualInput
        allowNT4Write = g.allowNT4Write
        nt4PrefixesText = g.nt4WritePrefixAllowlist.joined(separator: "\n")
        requirePerEnableApproval = g.requirePerEnableApproval
    }

    mutating func selectLevel(_ newLevel: AIPermissionLevel) {
        guard Self.desktopAllowedLevels.contains(newLevel) else { return }
        let preset = AIPolicy.preset(newLevel)
        load(from: preset)
        if newLevel == .askBeforeAct {
            requirePerEnableApproval = true
        }
    }

    func buildPolicy() -> Result<AIPolicy, AIUserMessageError> {
        guard Self.desktopAllowedLevels.contains(level) else {
            return .failure(.init(message: tr("当前阶段（ADR-0025）仅开放 Off、Read-Only、Sim-Only 与限仿真的 Ask-Before-Act。")))
        }
        guard let maxEnable = Self.parseDouble(maxEnableDurationText),
              maxEnable >= 0, maxEnable <= AIGuardrails.maximumEnableDurationSeconds else {
            return .failure(.init(message: tr("单次使能时长上限须在 0–3600 秒之间。")))
        }
        guard let leaseInterval = Self.parseDouble(leaseIntervalText),
              leaseInterval >= AIGuardrails.minimumLeaseIntervalSeconds,
              leaseInterval <= AIGuardrails.maximumLeaseIntervalSeconds else {
            return .failure(.init(message: tr("心跳续约周期须在 0.05–60 秒之间。")))
        }
        guard maxStickPercent.isFinite, maxStickPercent >= 0, maxStickPercent <= 100 else {
            return .failure(.init(message: tr("虚拟摇杆输出限幅须在 0%–100% 之间。")))
        }
        guard let idleRevoke = Self.parseDouble(idleRevokeText),
              idleRevoke >= AIGuardrails.minimumIdleRevokeSeconds,
              idleRevoke <= AIGuardrails.maximumIdleRevokeSeconds else {
            return .failure(.init(message: tr("空闲自动撤权时长须在 1–86400 秒之间。")))
        }

        let rawPrefixes = nt4PrefixesText
            .split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if rawPrefixes.count > AIGuardrails.maximumWritePrefixes {
            return .failure(.init(message: tr("NT4 主题前缀白名单最多支持 %d 条。", AIGuardrails.maximumWritePrefixes)))
        }
        for prefix in rawPrefixes {
            if !AIPolicy.isValidTopicName(prefix) || prefix.utf8.count > AIGuardrails.maximumWritePrefixBytes {
                return .failure(.init(message: tr("NT4 主题前缀「%@」不合法：必须以 / 开头、不含空白或控制字符且不超过 128 字节。", prefix)))
            }
        }

        if level == .off {
            return .success(.default)
        }

        var g = AIGuardrails()
        // ADR-0025 硬上限：始终关闭真机与维护重启授权
        g.allowRealRobot = false
        g.allowRestartRobotCode = false
        g.allowRebootRoboRIO = false
        g.maxEnableDurationSeconds = maxEnable
        g.leaseIntervalSeconds = leaseInterval
        g.maxStickMagnitude = (maxStickPercent / 100.0 * 1000).rounded() / 1000
        g.allowedModes = allowedModes.intersection(Self.desktopAllowedModes)
        g.allowVirtualInput = allowVirtualInput
        g.allowNT4Write = allowNT4Write
        g.nt4WritePrefixAllowlist = rawPrefixes
        g.requirePerEnableApproval = level == .askBeforeAct ? true : requirePerEnableApproval
        g.idleRevokeSeconds = idleRevoke
        return .success(AIPolicy(level: level, guardrails: g))
    }

    func changeSummary(against current: AIPolicy, effectiveLevel: AIPermissionLevel) -> (hasChanges: Bool, requiresIdle: Bool, isTightening: Bool)? {
        guard case .success(let proposed) = buildPolicy() else { return nil }
        let restores = proposed.level > effectiveLevel
        if proposed == current && !restores {
            return (false, false, false)
        }
        let change = AIPolicy.compare(from: current, to: proposed)
        let removesApproval = current.level == .askBeforeAct && proposed.level == .simOnly
        let revoke = proposed.level == .off || (current.level > .readOnly && proposed == .headlessReadOnly)
        let requiresIdle = restores || removesApproval || (!revoke && change.isRelaxation)
        let isTightening = change.isTightening || (current.level == .simOnly && proposed.level == .askBeforeAct) || proposed.level == .off
        return (true, requiresIdle, isTightening)
    }

    private static func parseDouble(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    private static func formatNumber(_ value: Double) -> String {
        if abs(value.rounded() - value) < 1e-6 {
            return String(Int(value.rounded()))
        }
        return String(format: "%.2f", value)
    }
}

// MARK: - 全局常驻 AI 状态徽章呈现

struct AIBadgePresentation: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case danger, warning, accent, neutral

        var color: Color {
            switch self {
            case .danger: return DSTheme.danger
            case .warning: return DSTheme.warning
            case .accent: return DSTheme.accent
            case .neutral: return DSTheme.textSecondary
            }
        }
    }

    var label: String
    var detail: String?
    var symbol: String
    var tone: Tone
    var prominent: Bool
    var pendingCount: Int

    static func resolve(from snapshot: AIControlSnapshot) -> AIBadgePresentation {
        let pending = snapshot.pendingApprovals.count
        if snapshot.owner != nil || (snapshot.safety.enabled && snapshot.activeLease != nil) {
            let remaining = snapshot.leaseSecondsRemaining.map { String(format: "%.1fs", $0) }
            return AIBadgePresentation(
                label: tr("AI 控车中"),
                detail: remaining,
                symbol: "cpu.fill",
                tone: .warning,
                prominent: true,
                pendingCount: pending
            )
        }
        if pending > 0 {
            return AIBadgePresentation(
                label: tr("AI 待审批"),
                detail: "\(pending)",
                symbol: "hand.raised.fill",
                tone: .warning,
                prominent: true,
                pendingCount: pending
            )
        }
        if snapshot.paused && snapshot.configuredLevel != .off {
            return AIBadgePresentation(
                label: tr("AI 已暂停"),
                detail: AIControlStrings.shortLevelName(snapshot.configuredLevel),
                symbol: "pause.circle.fill",
                tone: .warning,
                prominent: false,
                pendingCount: 0
            )
        }
        if !snapshot.sessions.isEmpty {
            return AIBadgePresentation(
                label: tr("AI 已接入"),
                detail: "\(snapshot.sessions.count)",
                symbol: "cpu",
                tone: .accent,
                prominent: false,
                pendingCount: 0
            )
        }
        if snapshot.listening {
            return AIBadgePresentation(
                label: tr("AI 监听中"),
                detail: AIControlStrings.shortLevelName(snapshot.effectiveLevel),
                symbol: "antenna.radiowaves.left.and.right",
                tone: .accent,
                prominent: false,
                pendingCount: 0
            )
        }
        if snapshot.configuredLevel != .off {
            return AIBadgePresentation(
                label: tr("AI 待监听"),
                detail: AIControlStrings.shortLevelName(snapshot.configuredLevel),
                symbol: "cpu",
                tone: .neutral,
                prominent: false,
                pendingCount: 0
            )
        }
        return AIBadgePresentation(
            label: tr("AI 关闭"),
            detail: nil,
            symbol: "cpu",
            tone: .neutral,
            prominent: false,
            pendingCount: 0
        )
    }
}

// MARK: - 中英双语文案映射

enum AIControlStrings {
    static func levelTitle(_ level: AIPermissionLevel) -> String {
        switch level {
        case .off: return tr("关闭 (Off)")
        case .readOnly: return tr("只读 (Read-Only)")
        case .simOnly: return tr("仅仿真 (Sim-Only)")
        case .askBeforeAct: return tr("逐次审批 (Ask-Before-Act)")
        case .benchTuning: return tr("台架调参 (Bench-Tuning)")
        case .fullAccess: return tr("完全访问 (Full-Access)")
        }
    }

    static func shortLevelName(_ level: AIPermissionLevel) -> String {
        switch level {
        case .off: return "Off"
        case .readOnly: return "Read-Only"
        case .simOnly: return "Sim-Only"
        case .askBeforeAct: return "Ask-Before-Act"
        case .benchTuning: return "Bench-Tuning"
        case .fullAccess: return "Full-Access"
        }
    }

    static func levelSubtitle(_ level: AIPermissionLevel) -> String {
        switch level {
        case .off: return tr("关闭本地 AI 接口，拒绝一切 CLI 接入。")
        case .readOnly: return tr("允许读取状态、日志与 NT4，禁止一切控制。")
        case .simOnly: return tr("仅允许控制本机 NI 127.0.0.1 回环仿真器。")
        case .askBeforeAct: return tr("仅限仿真；每次模式、使能、输入与 NT4 写入均需人工确认。")
        case .benchTuning: return tr("真机架空调参档位（Phase 4 解禁，当前不可启用）。")
        case .fullAccess: return tr("真机全模式档位（Phase 5 解禁，当前不可启用）。")
        }
    }

    static func modeName(_ mode: AIRobotMode) -> String {
        switch mode {
        case .teleop: return tr("遥控")
        case .autonomous: return tr("自动")
        case .test: return tr("测试")
        case .practice: return tr("练习赛")
        }
    }

    static func modeName(_ mode: NIMode) -> String {
        switch mode {
        case .teleoperated: return tr("遥控")
        case .autonomous: return tr("自动")
        case .test: return tr("测试")
        }
    }

    static func operatorEnableDenialText(_ result: AIDesktopHost.OperatorEnableCommitResult, mode: NIMode) -> String {
        switch result {
        case .committed:
            return ""
        case .modeMismatch:
            return tr("拒绝使能：%@", tr("控制模式已切换为%@，请确认后重新使能。", modeName(mode)))
        case .controlOccupied:
            return tr("拒绝使能：%@", tr("控制状态正在变化，请重新确认。"))
        case .safetyStopped:
            return tr("拒绝使能：%@", tr("安全状态已变化，请重新确认。"))
        }
    }

    static func modeName(raw: String) -> String {
        if let mode = AIRobotMode(rawValue: raw) { return modeName(mode) }
        return raw
    }

    static func decisionLabel(_ decision: AIAuditDecision) -> String {
        switch decision {
        case .allowed: return tr("放行")
        case .denied: return tr("拒绝")
        case .failed: return tr("失败")
        case .event: return tr("事件")
        }
    }

    static func stopReasonText(_ reason: String) -> String {
        switch reason {
        case "pause": return tr("人工暂停 AI")
        case "cutoff": return tr("人工紧急切断 AI")
        case "operator": return tr("操作员手动停机或接管")
        case "operator_disabled": return tr("操作员已失能")
        case "e-stop": return tr("本地急停触发")
        case "remote E-Stop", "robot_reports_estop": return tr("机器人回传急停")
        case "a-stop": return tr("自动阶段急停 (A-Stop)")
        case "physical input", "human_intervention": return tr("实体手柄介入或人工干预")
        case "global stop lost", "global_estop_not_ready": return tr("全局急停监听失效")
        case "monitor lost", "lifecycle_unavailable": return tr("生命周期监控不可用")
        case "link lost", "not_connected": return tr("机器人通信断开")
        case "watchdog", "watchdog_unhealthy": return tr("UI 看门狗异常")
        case "policy_tightened": return tr("策略收紧触发同步失能")
        case "lease_expired": return tr("租约续约超时")
        case "idle_revoked": return tr("空闲自动撤权")
        case "breaker_tripped": return tr("重试风暴触发熔断")
        case "session_closed": return tr("AI 会话断开")
        case "audit_failed": return tr("审计落盘失败（安全切断）")
        case "config_changed": return tr("连接或协议配置变更")
        case "disabled_by_owner": return tr("AI 会话主动失能")
        case "disabled_by_stop_request": return tr("收到停机请求失能")
        case "non_loopback_target": return tr("非本机回环目标")
        case "robot_code_missing": return tr("机器人程序未就绪")
        case "control_occupied": return tr("控制权被其他任务占用")
        default:
            if reason.hasPrefix("lifecycle:") { return tr("系统生命周期边界触发失能（%@）", reason) }
            if reason.hasPrefix("auto-disabled:") { return tr("控制环自动失能（%@）", reason) }
            return reason
        }
    }

    static func cliPathIssueText(_ reason: String) -> String {
        switch reason {
        case "insecure_directory_permissions":
            return tr("~/.local/bin 或上级用户目录对组或其他用户可写，出于安全考虑已拒绝修改；请先收紧目录权限后再重试。")
        case "occupied_by_file":
            return tr("~/.local/bin/msds-ai-cli 已被普通文件占用；为安全起见未自动覆盖，请人工确认并移走后再安装。")
        case "stale_or_foreign_symlink":
            return tr("~/.local/bin/msds-ai-cli 指向其他位置或旧应用副本；为安全起见未自动替换，请人工核查后重试。")
        case "unsafe_directory":
            return tr("~/.local 或 ~/.local/bin 目录本身是符号链接或不可信路径，已拒绝操作。")
        default:
            return tr("路径检查异常（%@）：目标目录权限不安全，或 ~/.local/bin/msds-ai-cli 已被普通文件或旧链接占用。为安全起见未自动覆盖，请人工核查后重试。", reason)
        }
    }

    static func denialText(_ denial: AIDenial) -> String {
        switch denial.reason {
        case "simulation_only":
            return tr("当前阶段（ADR-0025）禁止真机控制、Bench-Tuning、Full-Access 与重启类授权。")
        case "policy_relaxation_requires_disabled":
            return tr("放宽权限或恢复 AI 须在机器人失能、无练习赛、无实体手柄输入且无活跃审批时执行。")
        case "desktop_safety_unavailable":
            return tr("安全前置未就绪：请确认全局急停监听已就绪、生命周期监控正常、看门狗健康且无本地或远端急停。")
        case "resume_unavailable":
            return tr("当前无法恢复 AI（权限为 Off 或存在实体手柄输入）。")
        case "approval_blocked":
            return tr("当前无法批准：请确认未暂停、无实体手柄输入、已连接本机 NI 127.0.0.1 仿真器且机器人程序与安全门均已就绪。")
        case "approval_invalid_or_expired":
            return tr("审批请求已超时、已被处理或已因停机/策略变更作废。")
        case "cli_binary_missing_or_untrusted":
            return tr("未找到可信的随包 CLI 可执行文件（MatchSticksDriverStaionCLI），无法安装。")
        case "unsafe_cli_path":
            return tr("CLI 路径检查未通过：目标位置存在外来链接/普通文件，或用户目录权限对组/其他用户可写（未修改任何文件）。")
        case "desktop_unavailable":
            return tr("桌面 AI 宿主当前不可用（请先选择非 Off 档位，或检查审计目录与本机 IPC 端点权限）。")
        case "invalid_page":
            return tr("审计日志分页参数无效。")
        default:
            return tr("操作被拒绝（%@：%@）", denial.code.rawValue, denial.reason)
        }
    }
}
