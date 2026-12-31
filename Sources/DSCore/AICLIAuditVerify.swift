import Foundation

// MARK: - AI CLI 只读审计校验与 Phase 4A 台架预检（audit verify 子命令）
//
// 严格只读：
// - 绝不实例化 AIAuditLog（其初始化会创建目录、锁文件并向残缺尾行补写换行）；
// - 绝不连接机器人或打开任何 IPC / NT4 套接字，不调用任何 C 套接字 API（满足 socketCompatBoundary）；
// - 绝不修改、创建或删除任何审计日志、策略文件或辅助锁文件；
// - 策略加载复用 AIPolicyFile.load 与 AIPolicyFile.decode，保留符号链接、未知键、非法类型等 fail-closed 行为，
//   并在 --bench-4a 下同时审查原始声明策略（避免越权策略被无头天花板静默吞掉）；
// - 不使用 tr()（满足 localizationSourceCoverage），输出稳定英文机器可读 JSON 契约。

public enum AICLIAuditVerify {
    public static let reportVersion: Int64 = 1
    /// 单个审计文件读取上限（AIAuditLog 默认 16 MiB 轮转，预留 4x 缓冲防止极端轮转失败后拒读，同时防 OOM）
    public static let maximumFileBytes: Int64 = 64 * 1024 * 1024
    /// 单行字节上限（高于 IPC 1 MiB 帧上限，防止恶意超长单行撑爆内存）
    public static let maximumLineBytes: Int = 2 * 1024 * 1024
    /// 单次报告最多返回的详细异常条数（超限截断并保留准确总数）
    public static let maximumReportedAnomalies: Int = 256
    private static let readChunkBytes: Int = 65_536

    // Phase 4A 台架安全上界（对齐 docs/bench-checklist.md §2Q-1 / §2Q-4）
    public static let bench4aMaxLeaseIntervalSeconds: TimeInterval = 5.0
    public static let bench4aMaxIdleRevokeSeconds: TimeInterval = 3_600.0
    public static let bench4aMaxSimEnableDurationSeconds: TimeInterval = AIGuardrails.preset(for: .simOnly).maxEnableDurationSeconds

    public enum Verdict: String, Sendable, Equatable, CaseIterable {
        case pass
        case warn
        case fail
    }

    public enum AnomalySeverity: String, Sendable, Equatable {
        case warning
        case error
    }

    public struct Anomaly: Sendable, Equatable {
        public let kind: String
        public let severity: AnomalySeverity
        public let line: Int64?
        public let message: String
        public let details: AIJSON

        public init(kind: String, severity: AnomalySeverity, line: Int64? = nil, message: String, details: AIJSON = [:]) {
            self.kind = kind
            self.severity = severity
            self.line = line
            self.message = message
            self.details = details
        }

        public var json: AIJSON {
            [
                "kind": .string(kind),
                "severity": .string(severity.rawValue),
                "line": line.map(AIJSON.int) ?? .null,
                "message": .string(message),
                "details": details,
            ]
        }
    }

    public struct SequenceRange: Sendable, Equatable {
        public let first: Int64
        public let last: Int64
        public let min: Int64
        public let max: Int64
        public let contiguous: Bool
        public let startsAtOne: Bool
        public let gaps: Int64
        public let duplicates: Int64
        public let regressions: Int64

        public var json: AIJSON {
            [
                "first": .int(first),
                "last": .int(last),
                "min": .int(min),
                "max": .int(max),
                "contiguous": .bool(contiguous),
                "startsAtOne": .bool(startsAtOne),
                "gaps": .int(gaps),
                "duplicates": .int(duplicates),
                "regressions": .int(regressions),
            ]
        }
    }

    public struct FileSummary: Sendable, Equatable {
        public let path: String
        public let pathSource: String
        public let exists: Bool
        public let byteCount: Int64
        public let empty: Bool
        public let trailingNewlinePresent: Bool

        public var json: AIJSON {
            [
                "path": .string(path),
                "pathSource": .string(pathSource),
                "exists": .bool(exists),
                "byteCount": .int(byteCount),
                "empty": .bool(empty),
                "trailingNewlinePresent": .bool(trailingNewlinePresent),
            ]
        }
    }

    public struct AuditSummary: Sendable, Equatable {
        public let totalLines: Int64
        public let validEntries: Int64
        public let invalidLines: Int64
        public let blankLines: Int64
        public let truncatedTrailingLine: Bool
        public let sequenceRange: SequenceRange?
        public let earliestTimestamp: Double?
        public let latestTimestamp: Double?
        public let actionCounts: [String: Int64]
        public let decisionCounts: [String: Int64]
        public let errorCodeCounts: [String: Int64]
        public let sessionCount: Int64

        public var json: AIJSON {
            let timeRange: AIJSON
            if let earliest = earliestTimestamp, let latest = latestTimestamp {
                timeRange = ["earliest": .double(earliest), "latest": .double(latest)]
            } else {
                timeRange = .null
            }
            return [
                "totalLines": .int(totalLines),
                "validEntries": .int(validEntries),
                "invalidLines": .int(invalidLines),
                "blankLines": .int(blankLines),
                "truncatedTrailingLine": .bool(truncatedTrailingLine),
                "sequenceRange": sequenceRange?.json ?? .null,
                "timeRange": timeRange,
                "actionCounts": .object(actionCounts.mapValues(AIJSON.int)),
                "decisionCounts": .object(decisionCounts.mapValues(AIJSON.int)),
                "errorCodeCounts": .object(errorCodeCounts.mapValues(AIJSON.int)),
                "sessionCount": .int(sessionCount),
            ]
        }
    }

    public struct Report: Sendable, Equatable {
        public let mode: String
        public let verdict: Verdict
        public let integrityOk: Bool
        public let bench4aPassed: Bool?
        public let file: FileSummary
        public let summary: AuditSummary
        public let anomalies: [Anomaly]
        public let totalAnomalies: Int64
        public let errorAnomalies: Int64
        public let warningAnomalies: Int64
        public let anomaliesTruncated: Bool
        public let policy: AIJSON?
        public let bench4a: AIJSON?

        public var json: AIJSON {
            [
                "verifyVersion": .int(AICLIAuditVerify.reportVersion),
                "readOnly": true,
                "mode": .string(mode),
                "verdict": .string(verdict.rawValue),
                "integrityOk": .bool(integrityOk),
                "bench4aPassed": bench4aPassed.map(AIJSON.bool) ?? .null,
                "file": file.json,
                "summary": summary.json,
                "anomalies": .array(anomalies.map(\.json)),
                "anomalyCounts": [
                    "total": .int(totalAnomalies),
                    "errors": .int(errorAnomalies),
                    "warnings": .int(warningAnomalies),
                    "truncated": .bool(anomaliesTruncated),
                ],
                "policy": policy ?? .null,
                "bench4a": bench4a ?? .null,
            ]
        }
    }

    public struct Outcome: Sendable, Equatable {
        public let report: Report
        public let failureCode: AIErrorCode?
        public let failureMessage: String?
        public let failureDetail: String?

        public var ok: Bool { failureCode == nil }
    }

    // 能够使能机器人或维持使能租约的动作名
    private static let enableCapableActions: Set<String> = [
        "enable", "practice.start", "run.step", "run-step", "lease.renew", "robot.enable", "arm",
    ]
    // 高危维护动作名
    private static let maintenanceActions: Set<String> = [
        "robot.restartCode", "robot.reboot", "robot.restart-code", "robot.reboot-roborio", "restart", "reboot",
    ]
    // 其他非使能控制写动作名（在 4A Read-Only 干跑中同样不应被放行）
    private static let otherControlActions: Set<String> = [
        "mode.set", "input.set", "nt.set", "nt4.write",
    ]
    // 协议与 CLI 永久不存在的方法（若以 decision=allowed 出现在审计中属严重完整性/策略越界）
    private static let permanentlyAbsentActionSet: Set<String> = Set(AIPolicy.permanentlyAbsentMethods)

    // MARK: CLI 入口

    static func run(_ invocation: AICLI.Invocation, _ context: AICLI.Context, _ out: AICLI.Emitter) -> Int32 {
        let fileFlag = invocation.values["file"]
        if let fileFlag {
            let trimmed = fileFlag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !fileFlag.utf8.contains(0) else {
                return out.fail(AICLI.Failure(code: .invalidArgument, message: "option_--file_is_empty"))
            }
        }

        let policyFlag = invocation.values["policy"]
        if let policyFlag {
            let trimmed = policyFlag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !policyFlag.utf8.contains(0) else {
                return out.fail(AICLI.Failure(code: .invalidArgument, message: "option_--policy_is_empty"))
            }
        }

        let bench4a = invocation.flags.contains("bench-4a")
        let outcome = verify(
            filePath: fileFlag,
            policyPath: policyFlag,
            bench4a: bench4a,
            environment: context.environment
        )
        if let code = outcome.failureCode, let message = outcome.failureMessage {
            let failure = AICLI.Failure(code: code, message: message, detail: outcome.failureDetail)
            return out.fail(failure, data: ["result": outcome.report.json])
        }
        return out.succeed(outcome.report.json)
    }

    // MARK: 核心只读验证流程

    public static func verify(
        filePath: String?,
        policyPath: String? = nil,
        bench4a: Bool = false,
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
        fileManager: FileManager = .default
    ) -> Outcome {
        var collector = AnomalyCollector()

        // 1. 解析并只读检查策略文件（显式传了 --policy 或开启 --bench-4a 时执行）
        let shouldInspectPolicy = bench4a || policyPath != nil
        let policyEvaluation: PolicyEvaluation? = shouldInspectPolicy
            ? inspectPolicy(explicitFlagPath: policyPath, bench4a: bench4a, environment: environment, fileManager: fileManager)
            : nil

        // 2. 解析并只读扫描审计 JSONL 文件（绝不创建目录、锁文件或修改尾行）
        let resolvedFile = resolveAuditFilePath(explicitFlagPath: filePath, environment: environment, fileManager: fileManager)
        let auditScan = scanAuditFile(
            path: resolvedFile.path,
            pathSource: resolvedFile.source,
            bench4a: bench4a,
            collector: &collector,
            fileManager: fileManager
        )

        // 3. 汇总 Phase 4A 预检结论（若有）
        var bench4aJSON: AIJSON? = nil
        var bench4aPassed: Bool? = nil
        var bench4aFailure: (code: AIErrorCode, message: String, detail: String?)? = nil

        if bench4a {
            let policyResult = policyEvaluation!
            for violation in policyResult.bench4aViolations {
                collector.append(Anomaly(
                    kind: violation.kind,
                    severity: .error,
                    line: nil,
                    message: violation.message,
                    details: violation.details
                ))
            }
            for warning in policyResult.bench4aWarnings {
                collector.append(Anomaly(
                    kind: warning.kind,
                    severity: .warning,
                    line: nil,
                    message: warning.message,
                    details: warning.details
                ))
            }

            let policyOk = policyResult.criticalFailure == nil && policyResult.bench4aViolations.isEmpty
            let auditTrailOk = auditScan.fileFailure == nil
                && auditScan.integrityOk
                && auditScan.bench4aRealRobotEnables == 0
                && auditScan.bench4aControlViolations == 0
                && auditScan.bench4aMaintenanceViolations == 0
                && auditScan.bench4aRealRobotLeaseEvents == 0
            let passed = policyOk && auditTrailOk
            bench4aPassed = passed

            let checks: [AIJSON] = [
                [
                    "id": "policy_disallows_real_robot_enable",
                    "verdict": .string(policyResult.disallowsRealRobotEnable ? "pass" : "fail"),
                    "details": [
                        "requestedLevel": .string(policyResult.requestedLevel),
                        "effectiveLevel": .string(policyResult.effectiveLevel),
                        "requestedAllowRealRobot": .bool(policyResult.requestedAllowRealRobot),
                        "effectiveAllowRealRobot": .bool(policyResult.effectiveAllowRealRobot),
                        "requirePerEnableApproval": .bool(policyResult.requestedRequirePerEnableApproval),
                        "allowRestartRobotCode": .bool(policyResult.requestedAllowRestartRobotCode),
                        "allowRebootRoboRIO": .bool(policyResult.requestedAllowRebootRoboRIO),
                    ],
                ],
                [
                    "id": "policy_safe_lease_watchdog_bounds",
                    "verdict": .string(policyResult.safeBoundsOk ? "pass" : "fail"),
                    "details": [
                        "leaseIntervalSeconds": .double(policyResult.requestedLeaseIntervalSeconds),
                        "maxAllowedLeaseIntervalSeconds": .double(bench4aMaxLeaseIntervalSeconds),
                        "idleRevokeSeconds": .double(policyResult.requestedIdleRevokeSeconds),
                        "maxAllowedIdleRevokeSeconds": .double(bench4aMaxIdleRevokeSeconds),
                        "maxEnableDurationSeconds": .double(policyResult.requestedMaxEnableDurationSeconds),
                        "maxStickMagnitude": .double(policyResult.requestedMaxStickMagnitude),
                    ],
                ],
                [
                    "id": "audit_no_real_robot_enable",
                    "verdict": .string((auditScan.fileFailure == nil && auditScan.bench4aRealRobotEnables == 0
                                        && auditScan.bench4aControlViolations == 0
                                        && auditScan.bench4aMaintenanceViolations == 0
                                        && auditScan.bench4aRealRobotLeaseEvents == 0) ? "pass" : "fail"),
                    "details": [
                        "realRobotEnableCount": .int(auditScan.bench4aRealRobotEnables),
                        "unexpectedControlCount": .int(auditScan.bench4aControlViolations),
                        "maintenanceActionCount": .int(auditScan.bench4aMaintenanceViolations),
                        "realRobotLeaseEventCount": .int(auditScan.bench4aRealRobotLeaseEvents),
                        "loopbackEnableCount": .int(auditScan.bench4aLoopbackEnables),
                        "loopbackControlCount": .int(auditScan.bench4aLoopbackControls),
                        "deniedControlAttempts": .int(auditScan.deniedControlAttempts),
                    ],
                ],
                [
                    "id": "audit_integrity",
                    "verdict": .string((auditScan.fileFailure == nil && auditScan.integrityOk) ? "pass" : "fail"),
                    "details": [
                        "fileReadable": .bool(auditScan.fileFailure == nil),
                        "integrityOk": .bool(auditScan.integrityOk),
                        "validEntries": .int(auditScan.summary.validEntries),
                        "invalidLines": .int(auditScan.summary.invalidLines),
                    ],
                ],
            ]

            bench4aJSON = [
                "checklistSection": "2Q-1",
                "passed": .bool(passed),
                "policyOk": .bool(policyOk),
                "auditTrailOk": .bool(auditTrailOk),
                "realRobotEnableCount": .int(auditScan.bench4aRealRobotEnables),
                "unexpectedControlCount": .int(auditScan.bench4aControlViolations),
                "maintenanceActionCount": .int(auditScan.bench4aMaintenanceViolations),
                "realRobotLeaseEventCount": .int(auditScan.bench4aRealRobotLeaseEvents),
                "loopbackEnableCount": .int(auditScan.bench4aLoopbackEnables),
                "deniedControlAttempts": .int(auditScan.deniedControlAttempts),
                "policyViolationCount": .int(Int64(policyResult.bench4aViolations.count)),
                "checks": .array(checks),
            ]

            if !policyOk {
                if let policyCritical = policyResult.criticalFailure {
                    bench4aFailure = policyCritical
                } else if let first = policyResult.bench4aViolations.first {
                    bench4aFailure = (.deniedByPolicy, first.kind, first.message)
                }
            } else if auditScan.bench4aRealRobotEnables > 0 {
                bench4aFailure = (.deniedByPolicy, "bench_4a_real_robot_enable_detected",
                                  "\(auditScan.bench4aRealRobotEnables) real-robot or unverified enable entry(s)")
            } else if auditScan.bench4aMaintenanceViolations > 0 {
                bench4aFailure = (.deniedByPolicy, "bench_4a_maintenance_action_detected",
                                  "\(auditScan.bench4aMaintenanceViolations) maintenance action entry(s)")
            } else if auditScan.bench4aControlViolations > 0 {
                bench4aFailure = (.deniedByPolicy, "bench_4a_control_action_detected",
                                  "\(auditScan.bench4aControlViolations) unexpected control entry(s)")
            } else if auditScan.bench4aRealRobotLeaseEvents > 0 {
                bench4aFailure = (.deniedByPolicy, "bench_4a_real_robot_lease_event_detected",
                                  "\(auditScan.bench4aRealRobotLeaseEvents) real-robot lease event(s)")
            }
        }

        // 4. 决定主失败错误码与总判定（确保任何完整性错误、文件错误或策略/4A 违规都非零退出）
        let primaryFailure: (code: AIErrorCode, message: String, detail: String?)?
        if let fileFailure = auditScan.fileFailure {
            primaryFailure = fileFailure
        } else if let policyCritical = policyEvaluation?.criticalFailure {
            primaryFailure = policyCritical
        } else if let integrityFailure = auditScan.integrityFailure {
            primaryFailure = integrityFailure
        } else if let bench4aFailure {
            primaryFailure = bench4aFailure
        } else {
            primaryFailure = nil
        }

        let verdict: Verdict
        if primaryFailure != nil || collector.errorCount > 0 || bench4aPassed == false {
            verdict = .fail
        } else if collector.warningCount > 0 {
            verdict = .warn
        } else {
            verdict = .pass
        }

        let report = Report(
            mode: bench4a ? "bench-4a" : "standard",
            verdict: verdict,
            integrityOk: auditScan.fileFailure == nil && auditScan.integrityOk,
            bench4aPassed: bench4aPassed,
            file: auditScan.fileSummary,
            summary: auditScan.summary,
            anomalies: collector.items,
            totalAnomalies: collector.totalCount,
            errorAnomalies: collector.errorCount,
            warningAnomalies: collector.warningCount,
            anomaliesTruncated: collector.truncated,
            policy: policyEvaluation?.detailsJSON,
            bench4a: bench4aJSON
        )

        return Outcome(
            report: report,
            failureCode: primaryFailure?.code,
            failureMessage: primaryFailure?.message,
            failureDetail: primaryFailure?.detail
        )
    }

    // MARK: 审计文件路径定位（纯只读，绝不建目录）

    private static func resolveAuditFilePath(
        explicitFlagPath: String?,
        environment: (String) -> String?,
        fileManager: FileManager
    ) -> (path: String, source: String) {
        if let explicitFlagPath {
            return ((explicitFlagPath as NSString).expandingTildeInPath, "flag")
        }
        let desktop = defaultDesktopAuditPath(environment: environment, fileManager: fileManager)
        let desktopURL = URL(fileURLWithPath: desktop)
        if AISafePath.isSymbolicLink(desktopURL) || fileManager.fileExists(atPath: desktop) {
            return (desktop, "default_desktop")
        }
        let headless = defaultHeadlessAuditPath(environment: environment)
        let headlessURL = URL(fileURLWithPath: headless)
        if AISafePath.isSymbolicLink(headlessURL) || fileManager.fileExists(atPath: headless) {
            return (headless, "default_headless")
        }
        return (desktop, "default")
    }

    public static func defaultDesktopAuditPath(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
        fileManager: FileManager = .default
    ) -> String {
        let base: URL
        if let override = environment(AppSupportDirectory.overrideEnvironmentKey), !override.isEmpty {
            base = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
        }
        return base
            .appendingPathComponent(AppSupportDirectory.name, isDirectory: true)
            .appendingPathComponent("AI", isDirectory: true)
            .appendingPathComponent(AIAuditLog.fileName, isDirectory: false)
            .path
    }

    public static func defaultHeadlessAuditPath(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> String {
        let endpoint = AILocalEndpoint.headless(environment: environment)
        let tokenFile = endpoint.headlessTokenFilePath(environment: environment)
        let tokenDir = URL(fileURLWithPath: (tokenFile as NSString).deletingLastPathComponent, isDirectory: true)
        return tokenDir
            .appendingPathComponent(AIHeadlessHost.auditDirectoryName, isDirectory: true)
            .appendingPathComponent(AIAuditLog.fileName, isDirectory: false)
            .path
    }

    // MARK: 审计文件只读扫描与完整性校验

    private struct AnomalyCollector {
        private(set) var items: [Anomaly] = []
        private(set) var totalCount: Int64 = 0
        private(set) var errorCount: Int64 = 0
        private(set) var warningCount: Int64 = 0
        private(set) var truncated: Bool = false

        mutating func append(_ anomaly: Anomaly) {
            totalCount += 1
            switch anomaly.severity {
            case .error: errorCount += 1
            case .warning: warningCount += 1
            }
            if items.count < AICLIAuditVerify.maximumReportedAnomalies {
                items.append(anomaly)
            } else {
                truncated = true
            }
        }
    }

    private struct AuditScanResult {
        let fileSummary: FileSummary
        let summary: AuditSummary
        let integrityOk: Bool
        let fileFailure: (code: AIErrorCode, message: String, detail: String?)?
        let integrityFailure: (code: AIErrorCode, message: String, detail: String?)?
        let bench4aRealRobotEnables: Int64
        let bench4aControlViolations: Int64
        let bench4aMaintenanceViolations: Int64
        let bench4aRealRobotLeaseEvents: Int64
        let bench4aLoopbackEnables: Int64
        let bench4aLoopbackControls: Int64
        let deniedControlAttempts: Int64
    }

    private static func emptySummary() -> AuditSummary {
        var decisions: [String: Int64] = [:]
        for decision in AIAuditDecision.allCases { decisions[decision.rawValue] = 0 }
        return AuditSummary(
            totalLines: 0,
            validEntries: 0,
            invalidLines: 0,
            blankLines: 0,
            truncatedTrailingLine: false,
            sequenceRange: nil,
            earliestTimestamp: nil,
            latestTimestamp: nil,
            actionCounts: [:],
            decisionCounts: decisions,
            errorCodeCounts: [:],
            sessionCount: 0
        )
    }

    private static func scanAuditFile(
        path: String,
        pathSource: String,
        bench4a: Bool,
        collector: inout AnomalyCollector,
        fileManager: FileManager
    ) -> AuditScanResult {
        func failedFile(
            exists: Bool,
            byteCount: Int64,
            code: AIErrorCode,
            message: String,
            detail: String? = nil
        ) -> AuditScanResult {
            collector.append(Anomaly(kind: message, severity: .error, line: nil, message: detail ?? message))
            return AuditScanResult(
                fileSummary: FileSummary(
                    path: path,
                    pathSource: pathSource,
                    exists: exists,
                    byteCount: byteCount,
                    empty: byteCount == 0,
                    trailingNewlinePresent: false
                ),
                summary: emptySummary(),
                integrityOk: false,
                fileFailure: (code, message, detail),
                integrityFailure: nil,
                bench4aRealRobotEnables: 0,
                bench4aControlViolations: 0,
                bench4aMaintenanceViolations: 0,
                bench4aRealRobotLeaseEvents: 0,
                bench4aLoopbackEnables: 0,
                bench4aLoopbackControls: 0,
                deniedControlAttempts: 0
            )
        }

        let url = URL(fileURLWithPath: path)
        // 先按路径本身查符号链接（含悬空链接），绝不跟随
        if AISafePath.isSymbolicLink(url) {
            return failedFile(exists: true, byteCount: 0, code: .ioError, message: "audit_file_is_symbolic_link")
        }
        guard fileManager.fileExists(atPath: url.path) else {
            return failedFile(exists: false, byteCount: 0, code: .notFound, message: "audit_file_not_found")
        }
        guard AISafePath.isRegularFile(url) else {
            return failedFile(exists: true, byteCount: 0, code: .ioError, message: "audit_file_not_regular")
        }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let sizeNumber = attributes[.size] as? NSNumber else {
            return failedFile(exists: true, byteCount: 0, code: .ioError, message: "audit_file_unreadable")
        }
        let byteCount = sizeNumber.int64Value
        if byteCount > maximumFileBytes {
            return failedFile(
                exists: true,
                byteCount: byteCount,
                code: .exceededLimit,
                message: "audit_file_too_large",
                detail: "file size \(byteCount) exceeds limit \(maximumFileBytes)"
            )
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            return failedFile(exists: true, byteCount: byteCount, code: .ioError, message: "audit_file_unreadable")
        }
        defer { try? handle.close() }

        // 空文件（0 字节）：AIAuditLog 刚创建或刚轮转的合法初始态，不判损坏，给出告警提示
        if byteCount == 0 {
            collector.append(Anomaly(
                kind: "empty_audit_log",
                severity: .warning,
                line: nil,
                message: "audit log file is empty (0 bytes)"
            ))
            return AuditScanResult(
                fileSummary: FileSummary(
                    path: path,
                    pathSource: pathSource,
                    exists: true,
                    byteCount: 0,
                    empty: true,
                    trailingNewlinePresent: false
                ),
                summary: emptySummary(),
                integrityOk: true,
                fileFailure: nil,
                integrityFailure: nil,
                bench4aRealRobotEnables: 0,
                bench4aControlViolations: 0,
                bench4aMaintenanceViolations: 0,
                bench4aRealRobotLeaseEvents: 0,
                bench4aLoopbackEnables: 0,
                bench4aLoopbackControls: 0,
                deniedControlAttempts: 0
            )
        }

        var state = LineScanState()
        var currentLine = Data()
        var currentLineOversized = false
        var totalBytesRead: Int64 = 0
        var lastByteWasNewline = false

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: readChunkBytes)
            } catch {
                return failedFile(exists: true, byteCount: byteCount, code: .ioError, message: "audit_file_read_error")
            }
            guard let chunk, !chunk.isEmpty else { break }
            totalBytesRead += Int64(chunk.count)
            lastByteWasNewline = chunk.last == 0x0A
            if totalBytesRead > maximumFileBytes {
                return failedFile(
                    exists: true,
                    byteCount: totalBytesRead,
                    code: .exceededLimit,
                    message: "audit_file_too_large",
                    detail: "stream read exceeded limit \(maximumFileBytes)"
                )
            }

            var remainder = chunk[...]
            while let newlineIndex = remainder.firstIndex(of: 0x0A) {
                let slice = remainder[..<newlineIndex]
                if !currentLineOversized {
                    if currentLine.count + slice.count > maximumLineBytes {
                        currentLineOversized = true
                        currentLine.removeAll(keepingCapacity: false)
                    } else {
                        currentLine.append(contentsOf: slice)
                    }
                }
                state.consumeLine(
                    currentLine,
                    oversized: currentLineOversized,
                    terminatedByNewline: true,
                    bench4a: bench4a,
                    collector: &collector
                )
                currentLine.removeAll(keepingCapacity: true)
                currentLineOversized = false
                remainder = remainder[remainder.index(after: newlineIndex)...]
            }
            if !remainder.isEmpty && !currentLineOversized {
                if currentLine.count + remainder.count > maximumLineBytes {
                    currentLineOversized = true
                    currentLine.removeAll(keepingCapacity: false)
                } else {
                    currentLine.append(contentsOf: remainder)
                }
            }
        }

        if !currentLine.isEmpty || currentLineOversized {
            state.consumeLine(
                currentLine,
                oversized: currentLineOversized,
                terminatedByNewline: false,
                bench4a: bench4a,
                collector: &collector
            )
        }

        if state.validEntries == 0 && state.invalidLines == 0 && state.blankLines > 0 {
            collector.append(Anomaly(
                kind: "empty_audit_log",
                severity: .warning,
                line: nil,
                message: "audit log contains only blank lines and no entries"
            ))
        }

        let sequenceRange: SequenceRange?
        if let first = state.firstSequence, let last = state.lastSequence,
           let minSeq = state.minSequence, let maxSeq = state.maxSequence {
            let contiguous = state.sequenceGaps == 0 && state.sequenceDuplicates == 0 && state.sequenceRegressions == 0
            sequenceRange = SequenceRange(
                first: first,
                last: last,
                min: minSeq,
                max: maxSeq,
                contiguous: contiguous,
                startsAtOne: first == 1,
                gaps: state.sequenceGaps,
                duplicates: state.sequenceDuplicates,
                regressions: state.sequenceRegressions
            )
        } else {
            sequenceRange = nil
        }

        let summary = AuditSummary(
            totalLines: state.lineNumber,
            validEntries: state.validEntries,
            invalidLines: state.invalidLines,
            blankLines: state.blankLines,
            truncatedTrailingLine: state.truncatedTrailingLine,
            sequenceRange: sequenceRange,
            earliestTimestamp: state.earliestTimestamp,
            latestTimestamp: state.latestTimestamp,
            actionCounts: state.actionCounts,
            decisionCounts: state.decisionCounts,
            errorCodeCounts: state.errorCodeCounts,
            sessionCount: Int64(state.sessions.count)
        )

        let integrityOk = state.firstIntegrityFailure == nil
            && state.invalidLines == 0
            && !state.truncatedTrailingLine
            && state.sequenceGaps == 0
            && state.sequenceDuplicates == 0
            && state.sequenceRegressions == 0
            && state.absentActionAllowedCount == 0

        let fileSummary = FileSummary(
            path: path,
            pathSource: pathSource,
            exists: true,
            byteCount: totalBytesRead,
            empty: totalBytesRead == 0 || (state.validEntries == 0 && state.invalidLines == 0),
            trailingNewlinePresent: lastByteWasNewline
        )

        return AuditScanResult(
            fileSummary: fileSummary,
            summary: summary,
            integrityOk: integrityOk,
            fileFailure: nil,
            integrityFailure: state.firstIntegrityFailure,
            bench4aRealRobotEnables: state.bench4aRealRobotEnables,
            bench4aControlViolations: state.bench4aControlViolations,
            bench4aMaintenanceViolations: state.bench4aMaintenanceViolations,
            bench4aRealRobotLeaseEvents: state.bench4aRealRobotLeaseEvents,
            bench4aLoopbackEnables: state.bench4aLoopbackEnables,
            bench4aLoopbackControls: state.bench4aLoopbackControls,
            deniedControlAttempts: state.deniedControlAttempts
        )
    }

    private struct LineScanState {
        var lineNumber: Int64 = 0
        var validEntries: Int64 = 0
        var invalidLines: Int64 = 0
        var blankLines: Int64 = 0
        var truncatedTrailingLine: Bool = false

        var firstSequence: Int64? = nil
        var lastSequence: Int64? = nil
        var minSequence: Int64? = nil
        var maxSequence: Int64? = nil
        var previousSequence: Int64? = nil
        var seenSequences: Set<Int64> = []
        var sequenceGaps: Int64 = 0
        var sequenceDuplicates: Int64 = 0
        var sequenceRegressions: Int64 = 0

        var earliestTimestamp: Double? = nil
        var latestTimestamp: Double? = nil
        var actionCounts: [String: Int64] = [:]
        var decisionCounts: [String: Int64] = {
            var dict: [String: Int64] = [:]
            for decision in AIAuditDecision.allCases { dict[decision.rawValue] = 0 }
            return dict
        }()
        var errorCodeCounts: [String: Int64] = [:]
        var sessions: Set<String> = []

        var absentActionAllowedCount: Int64 = 0
        var bench4aRealRobotEnables: Int64 = 0
        var bench4aControlViolations: Int64 = 0
        var bench4aMaintenanceViolations: Int64 = 0
        var bench4aRealRobotLeaseEvents: Int64 = 0
        var bench4aLoopbackEnables: Int64 = 0
        var bench4aLoopbackControls: Int64 = 0
        var deniedControlAttempts: Int64 = 0

        var firstIntegrityFailure: (code: AIErrorCode, message: String, detail: String?)? = nil

        mutating func noteIntegrityFailure(_ code: AIErrorCode, _ message: String, detail: String? = nil) {
            if firstIntegrityFailure == nil {
                firstIntegrityFailure = (code, message, detail)
            }
        }

        mutating func consumeLine(
            _ rawLine: Data,
            oversized: Bool,
            terminatedByNewline: Bool,
            bench4a: Bool,
            collector: inout AnomalyCollector
        ) {
            lineNumber += 1
            let currentLineNumber = lineNumber

            if oversized {
                invalidLines += 1
                if !terminatedByNewline { truncatedTrailingLine = true }
                let kind = terminatedByNewline ? "line_too_large" : "truncated_trailing_line"
                collector.append(Anomaly(
                    kind: kind,
                    severity: .error,
                    line: currentLineNumber,
                    message: "line exceeds maximum byte limit (\(AICLIAuditVerify.maximumLineBytes))"
                ))
                noteIntegrityFailure(.corruptFile, "audit_\(kind)", detail: "line \(currentLineNumber)")
                return
            }

            // 兼容 Windows CRLF：只剥除末尾单个 CR
            var line = rawLine
            if line.last == 0x0D { line.removeLast() }

            // 空白行（含空行或仅空格/制表符）
            if line.isEmpty || line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
                blankLines += 1
                let kind = terminatedByNewline ? "blank_line" : "blank_trailing_line"
                collector.append(Anomaly(
                    kind: kind,
                    severity: .warning,
                    line: currentLineNumber,
                    message: "blank line in audit log"
                ))
                return
            }

            // 严格 JSON 解码（拒绝非法 UTF-8、重复键、裸控制字符、截断对象）
            let decoded: AIJSON
            do {
                decoded = try AIJSON.decode(line)
            } catch let error as AIJSONDecodeError {
                invalidLines += 1
                if !terminatedByNewline {
                    truncatedTrailingLine = true
                    collector.append(Anomaly(
                        kind: "truncated_trailing_line",
                        severity: .error,
                        line: currentLineNumber,
                        message: "trailing line without newline is incomplete or invalid JSON",
                        details: ["parseError": .string(error.description)]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_truncated_trailing_line", detail: "line \(currentLineNumber)")
                } else {
                    collector.append(Anomaly(
                        kind: "invalid_json",
                        severity: .error,
                        line: currentLineNumber,
                        message: "line is not valid JSON",
                        details: ["parseError": .string(error.description)]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_invalid_json", detail: "line \(currentLineNumber)")
                }
                return
            } catch {
                invalidLines += 1
                let kind = terminatedByNewline ? "invalid_json" : "truncated_trailing_line"
                if !terminatedByNewline { truncatedTrailingLine = true }
                collector.append(Anomaly(kind: kind, severity: .error, line: currentLineNumber, message: "line decode failed"))
                noteIntegrityFailure(.corruptFile, "audit_\(kind)", detail: "line \(currentLineNumber)")
                return
            }

            guard let object = decoded.objectValue else {
                invalidLines += 1
                if !terminatedByNewline { truncatedTrailingLine = true }
                collector.append(Anomaly(
                    kind: "non_object_record",
                    severity: .error,
                    line: currentLineNumber,
                    message: "audit line must be a JSON object"
                ))
                noteIntegrityFailure(.corruptFile, "audit_non_object_record", detail: "line \(currentLineNumber)")
                return
            }

            // 若尾行无换行但本身是完整 JSON，记录告警（不误判为截断损坏）
            if !terminatedByNewline {
                collector.append(Anomaly(
                    kind: "missing_trailing_newline",
                    severity: .warning,
                    line: currentLineNumber,
                    message: "final audit record is valid JSON but missing trailing newline"
                ))
            }

            // 校验必填与可选字段
            var fieldValid = true

            var parsedSeq: Int64?
            if let rawSeq = object["seq"] {
                if let seq = rawSeq.intValue, seq >= 1 {
                    parsedSeq = seq
                } else {
                    fieldValid = false
                    collector.append(Anomaly(
                        kind: "invalid_field",
                        severity: .error,
                        line: currentLineNumber,
                        message: "seq must be a positive integer",
                        details: ["field": "seq"]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_invalid_field", detail: "line \(currentLineNumber) field seq")
                }
            } else {
                fieldValid = false
                collector.append(Anomaly(
                    kind: "missing_required_field",
                    severity: .error,
                    line: currentLineNumber,
                    message: "missing required field seq",
                    details: ["field": "seq"]
                ))
                noteIntegrityFailure(.corruptFile, "audit_missing_required_field", detail: "line \(currentLineNumber) field seq")
            }

            var parsedTime: Double?
            if let rawTime = object["time"] {
                if let timestamp = rawTime.doubleValue, timestamp.isFinite, timestamp >= 0 {
                    parsedTime = timestamp
                } else {
                    fieldValid = false
                    collector.append(Anomaly(
                        kind: "invalid_field",
                        severity: .error,
                        line: currentLineNumber,
                        message: "time must be a non-negative finite number",
                        details: ["field": "time"]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_invalid_field", detail: "line \(currentLineNumber) field time")
                }
            } else {
                fieldValid = false
                collector.append(Anomaly(
                    kind: "missing_required_field",
                    severity: .error,
                    line: currentLineNumber,
                    message: "missing required field time",
                    details: ["field": "time"]
                ))
                noteIntegrityFailure(.corruptFile, "audit_missing_required_field", detail: "line \(currentLineNumber) field time")
            }

            var parsedSession: String?
            if let rawSession = object["session"] {
                if let session = rawSession.stringValue, !session.isEmpty {
                    parsedSession = session
                } else {
                    fieldValid = false
                    collector.append(Anomaly(
                        kind: "invalid_field",
                        severity: .error,
                        line: currentLineNumber,
                        message: "session must be a non-empty string",
                        details: ["field": "session"]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_invalid_field", detail: "line \(currentLineNumber) field session")
                }
            } else {
                fieldValid = false
                collector.append(Anomaly(
                    kind: "missing_required_field",
                    severity: .error,
                    line: currentLineNumber,
                    message: "missing required field session",
                    details: ["field": "session"]
                ))
                noteIntegrityFailure(.corruptFile, "audit_missing_required_field", detail: "line \(currentLineNumber) field session")
            }

            var parsedAction: String?
            if let rawAction = object["action"] {
                if let action = rawAction.stringValue, !action.isEmpty {
                    parsedAction = action
                } else {
                    fieldValid = false
                    collector.append(Anomaly(
                        kind: "invalid_field",
                        severity: .error,
                        line: currentLineNumber,
                        message: "action must be a non-empty string",
                        details: ["field": "action"]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_invalid_field", detail: "line \(currentLineNumber) field action")
                }
            } else {
                fieldValid = false
                collector.append(Anomaly(
                    kind: "missing_required_field",
                    severity: .error,
                    line: currentLineNumber,
                    message: "missing required field action",
                    details: ["field": "action"]
                ))
                noteIntegrityFailure(.corruptFile, "audit_missing_required_field", detail: "line \(currentLineNumber) field action")
            }

            if object["params"] == nil {
                fieldValid = false
                collector.append(Anomaly(
                    kind: "missing_required_field",
                    severity: .error,
                    line: currentLineNumber,
                    message: "missing required field params",
                    details: ["field": "params"]
                ))
                noteIntegrityFailure(.corruptFile, "audit_missing_required_field", detail: "line \(currentLineNumber) field params")
            }

            var parsedDecision: AIAuditDecision?
            if let rawDecision = object["decision"] {
                if let text = rawDecision.stringValue, let decision = AIAuditDecision(rawValue: text) {
                    parsedDecision = decision
                } else {
                    fieldValid = false
                    collector.append(Anomaly(
                        kind: "invalid_field",
                        severity: .error,
                        line: currentLineNumber,
                        message: "decision must be one of allowed, denied, failed, event",
                        details: ["field": "decision"]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_invalid_field", detail: "line \(currentLineNumber) field decision")
                }
            } else {
                fieldValid = false
                collector.append(Anomaly(
                    kind: "missing_required_field",
                    severity: .error,
                    line: currentLineNumber,
                    message: "missing required field decision",
                    details: ["field": "decision"]
                ))
                noteIntegrityFailure(.corruptFile, "audit_missing_required_field", detail: "line \(currentLineNumber) field decision")
            }

            var parsedErrorCode: AIErrorCode?
            if let rawErrorCode = object["errorCode"], !rawErrorCode.isNull {
                if let text = rawErrorCode.stringValue, let code = AIErrorCode(rawValue: text) {
                    parsedErrorCode = code
                } else {
                    fieldValid = false
                    collector.append(Anomaly(
                        kind: "invalid_field",
                        severity: .error,
                        line: currentLineNumber,
                        message: "errorCode must be a recognized AIErrorCode string",
                        details: ["field": "errorCode"]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_invalid_field", detail: "line \(currentLineNumber) field errorCode")
                }
            }

            if let rawReason = object["reason"], !rawReason.isNull, rawReason.stringValue == nil {
                fieldValid = false
                collector.append(Anomaly(
                    kind: "invalid_field",
                    severity: .error,
                    line: currentLineNumber,
                    message: "reason must be a string",
                    details: ["field": "reason"]
                ))
                noteIntegrityFailure(.corruptFile, "audit_invalid_field", detail: "line \(currentLineNumber) field reason")
            }

            // 即使部分字段缺失（例如恶意删掉 time 或 seq），仍检查越权动作与 --bench-4a 违规，避免漏报
            let params = object["params"] ?? .null
            if let action = parsedAction, let decision = parsedDecision {
                inspectActionSemantics(
                    action: action,
                    decision: decision,
                    params: params,
                    line: currentLineNumber,
                    bench4a: bench4a,
                    collector: &collector
                )
            }

            guard fieldValid, let seq = parsedSeq, let time = parsedTime,
                  let session = parsedSession, let action = parsedAction, let decision = parsedDecision else {
                invalidLines += 1
                return
            }

            validEntries += 1
            let safeAction = AIUntrustedData.sanitizedText(action, maximumBytes: AIAuditRecord.maximumActionBytes)
            actionCounts[safeAction, default: 0] += 1
            decisionCounts[decision.rawValue, default: 0] += 1
            if let parsedErrorCode {
                errorCodeCounts[parsedErrorCode.rawValue, default: 0] += 1
            }
            sessions.insert(session)

            if earliestTimestamp == nil || time < earliestTimestamp! { earliestTimestamp = time }
            if latestTimestamp == nil || time > latestTimestamp! { latestTimestamp = time }

            // 序号连续性校验（防 Int64.max 溢出）
            if firstSequence == nil { firstSequence = seq }
            lastSequence = seq
            if minSequence == nil || seq < minSequence! { minSequence = seq }
            if maxSequence == nil || seq > maxSequence! { maxSequence = seq }

            if let prev = previousSequence {
                if seq == prev {
                    sequenceDuplicates += 1
                    collector.append(Anomaly(
                        kind: "sequence_duplicate",
                        severity: .error,
                        line: currentLineNumber,
                        message: "duplicate sequence number \(seq)",
                        details: [
                            "previous": .int(prev),
                            "actual": .int(seq),
                            "expected": prev < Int64.max ? .int(prev + 1) : .null,
                        ]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_sequence_duplicate", detail: "line \(currentLineNumber) seq \(seq)")
                } else if seq < prev {
                    sequenceRegressions += 1
                    let alreadySeen = seenSequences.contains(seq)
                    if alreadySeen { sequenceDuplicates += 1 }
                    collector.append(Anomaly(
                        kind: "sequence_regression",
                        severity: .error,
                        line: currentLineNumber,
                        message: "sequence regressed from \(prev) to \(seq)",
                        details: [
                            "previous": .int(prev),
                            "actual": .int(seq),
                            "expected": prev < Int64.max ? .int(prev + 1) : .null,
                            "alreadySeen": .bool(alreadySeen),
                        ]
                    ))
                    noteIntegrityFailure(.corruptFile, "audit_sequence_regression", detail: "line \(currentLineNumber) seq \(seq)")
                } else {
                    if prev < Int64.max && seq > prev + 1 {
                        let missing = seq - prev - 1
                        sequenceGaps += 1
                        collector.append(Anomaly(
                            kind: "sequence_gap",
                            severity: .error,
                            line: currentLineNumber,
                            message: "sequence gap: expected \(prev + 1), found \(seq) (\(missing) missing)",
                            details: [
                                "previous": .int(prev),
                                "expected": .int(prev + 1),
                                "actual": .int(seq),
                                "missingCount": .int(missing),
                            ]
                        ))
                        noteIntegrityFailure(.corruptFile, "audit_sequence_gap", detail: "line \(currentLineNumber) seq \(seq)")
                    }
                    if seenSequences.contains(seq) {
                        sequenceDuplicates += 1
                        collector.append(Anomaly(
                            kind: "sequence_duplicate",
                            severity: .error,
                            line: currentLineNumber,
                            message: "duplicate sequence number \(seq) already seen earlier",
                            details: [
                                "previous": .int(prev),
                                "actual": .int(seq),
                                "expected": prev < Int64.max ? .int(prev + 1) : .null,
                                "afterRegression": true,
                            ]
                        ))
                        noteIntegrityFailure(.corruptFile, "audit_sequence_duplicate", detail: "line \(currentLineNumber) seq \(seq)")
                    }
                }
            }
            seenSequences.insert(seq)
            previousSequence = seq
        }

        private mutating func inspectActionSemantics(
            action: String,
            decision: AIAuditDecision,
            params: AIJSON,
            line: Int64,
            bench4a: Bool,
            collector: inout AnomalyCollector
        ) {
            let safeAction = AIUntrustedData.sanitizedText(action, maximumBytes: AIAuditRecord.maximumActionBytes)

            // 永久不存在的方法绝不允许在审计日志中以 decision=allowed 出现
            if decision == .allowed && AICLIAuditVerify.permanentlyAbsentActionSet.contains(action) {
                absentActionAllowedCount += 1
                collector.append(Anomaly(
                    kind: "permanently_absent_action_allowed",
                    severity: .error,
                    line: line,
                    message: "permanently absent action '\(safeAction)' recorded as allowed",
                    details: ["action": .string(safeAction)]
                ))
                noteIntegrityFailure(.deniedByPolicy, "permanently_absent_action_allowed", detail: "line \(line) action \(safeAction)")
            }

            guard bench4a else { return }

            let isEnable = AICLIAuditVerify.enableCapableActions.contains(action)
            let isMaintenance = AICLIAuditVerify.maintenanceActions.contains(action)
            let isOtherControl = AICLIAuditVerify.otherControlActions.contains(action)

            if decision == .denied && (isEnable || isMaintenance || isOtherControl) {
                deniedControlAttempts += 1
                return
            }

            let targetClassification = AICLIAuditVerify.classifyAuditTarget(params)

            if isEnable && decision == .allowed {
                switch targetClassification {
                case .provenLoopback(let targetHost):
                    bench4aLoopbackEnables += 1
                    collector.append(Anomaly(
                        kind: "loopback_enable_observed_in_bench_4a",
                        severity: .warning,
                        line: line,
                        message: "loopback enable '\(safeAction)' observed during bench-4a check",
                        details: ["action": .string(safeAction), "target": targetHost.map(AIJSON.string) ?? .null]
                    ))
                case .explicitRealRobot(let targetHost, let detail), .unverified(let targetHost, let detail):
                    bench4aRealRobotEnables += 1
                    collector.append(Anomaly(
                        kind: "real_robot_enable_detected",
                        severity: .error,
                        line: line,
                        message: "unexpected real-robot or unverified enable '\(safeAction)' allowed in bench-4a audit trail",
                        details: [
                            "action": .string(safeAction),
                            "target": targetHost.map(AIJSON.string) ?? .null,
                            "classification": .string(detail),
                        ]
                    ))
                }
                return
            }

            if isMaintenance && decision == .allowed {
                bench4aMaintenanceViolations += 1
                collector.append(Anomaly(
                    kind: "maintenance_action_allowed_in_bench_4a",
                    severity: .error,
                    line: line,
                    message: "high-risk maintenance action '\(safeAction)' allowed in bench-4a audit trail",
                    details: ["action": .string(safeAction)]
                ))
                return
            }

            if isOtherControl && decision == .allowed {
                switch targetClassification {
                case .provenLoopback(let targetHost):
                    bench4aLoopbackControls += 1
                    collector.append(Anomaly(
                        kind: "loopback_control_observed_in_bench_4a",
                        severity: .warning,
                        line: line,
                        message: "loopback control action '\(safeAction)' observed during bench-4a check",
                        details: ["action": .string(safeAction), "target": targetHost.map(AIJSON.string) ?? .null]
                    ))
                case .explicitRealRobot(let targetHost, let detail), .unverified(let targetHost, let detail):
                    bench4aControlViolations += 1
                    collector.append(Anomaly(
                        kind: "real_robot_control_detected",
                        severity: .error,
                        line: line,
                        message: "unexpected control action '\(safeAction)' allowed in bench-4a read-only audit trail",
                        details: [
                            "action": .string(safeAction),
                            "target": targetHost.map(AIJSON.string) ?? .null,
                            "classification": .string(detail),
                        ]
                    ))
                }
                return
            }

            // lease.event 若携带显式非回环标记，同样标为真机租约异常
            if action == "lease.event" {
                if case .explicitRealRobot(let targetHost, let detail) = targetClassification {
                    bench4aRealRobotLeaseEvents += 1
                    collector.append(Anomaly(
                        kind: "real_robot_lease_event_detected",
                        severity: .error,
                        line: line,
                        message: "real-robot lease event detected in bench-4a audit trail",
                        details: [
                            "action": .string(safeAction),
                            "target": targetHost.map(AIJSON.string) ?? .null,
                            "classification": .string(detail),
                        ]
                    ))
                }
            }
        }
    }

    private enum TargetClassification {
        case explicitRealRobot(host: String?, reason: String)
        case provenLoopback(host: String?)
        case unverified(host: String?, reason: String)
    }

    /// 识别审计 params 中的目标信息。遵循 AIPolicyTarget 的 fail-closed 原则：
    /// 显式非回环/真机标记判为真机；仅在显式布尔 verifiedLoopback/targetLoopback == true 且全部主机字段为回环且无冲突时才判为已核实回环；
    /// 非布尔标志、未带核实标记的 localhost/127.0.0.1 或缺失目标元数据一律判为未核实（在 4A 下按真机拦截）。
    private static func classifyAuditTarget(_ params: AIJSON) -> TargetClassification {
        guard let object = params.objectValue else {
            return .unverified(host: nil, reason: "no_target_metadata")
        }

        // 先查显式真机布尔标记（非布尔值按 fail-closed 拒绝放行）
        for key in ["realRobot", "allowRealRobot"] {
            if let value = object[key], !value.isNull {
                guard let flag = value.boolValue else {
                    return .unverified(host: extractHostString(object), reason: "non_boolean_real_robot_flag")
                }
                if flag {
                    return .explicitRealRobot(host: extractHostString(object), reason: "explicit_real_robot_flag")
                }
            }
        }

        // 再查全部可能的回环核实布尔标志（任意一处为 false 判真机，任意一处非布尔 fail-closed，冲突不得互盖）
        var loopbackFlagValues: [AIJSON] = []
        if let v = object["verifiedLoopback"], !v.isNull { loopbackFlagValues.append(v) }
        if let v = object["targetLoopback"], !v.isNull { loopbackFlagValues.append(v) }
        if let targetObj = object["target"]?.objectValue {
            if let v = targetObj["verifiedLoopback"], !v.isNull { loopbackFlagValues.append(v) }
            if let v = targetObj["targetLoopback"], !v.isNull { loopbackFlagValues.append(v) }
        }
        var hasExplicitLoopbackTrue = false
        var hasNonBooleanLoopbackFlag = false
        for value in loopbackFlagValues {
            if let flag = value.boolValue {
                if !flag {
                    return .explicitRealRobot(host: extractHostString(object), reason: "loopback_flag_false")
                }
                hasExplicitLoopbackTrue = true
            } else {
                hasNonBooleanLoopbackFlag = true
            }
        }

        // 检查所有主机/目标字段的类型与回环合法性
        let hostKeys = ["host", "peer", "address", "robotHost", "configuredHost"]
        var hasMalformedHostField = false
        for key in hostKeys {
            if let value = object[key], !value.isNull, value.stringValue == nil {
                hasMalformedHostField = true
            }
        }
        if let targetValue = object["target"], !targetValue.isNull,
           targetValue.stringValue == nil, targetValue.objectValue == nil {
            hasMalformedHostField = true
        }
        if let targetObj = object["target"]?.objectValue {
            for key in ["host", "peer", "address"] {
                if let value = targetObj[key], !value.isNull, value.stringValue == nil {
                    hasMalformedHostField = true
                }
            }
        }

        let hostCandidates = extractAllHostStrings(object)
        for candidate in hostCandidates {
            if !AIPolicy.isLoopbackHost(candidate) {
                let safeHost = AIUntrustedData.sanitizedText(candidate, maximumBytes: 128)
                return .explicitRealRobot(host: safeHost, reason: "non_loopback_target")
            }
        }

        if hasNonBooleanLoopbackFlag {
            return .unverified(host: extractHostString(object), reason: "non_boolean_loopback_flag")
        }
        if hasMalformedHostField {
            return .unverified(host: extractHostString(object), reason: "malformed_target_field")
        }

        // 严格对齐 AIPolicyTarget：只有显式布尔 verifiedLoopback / targetLoopback == true 才算已核实回环；
        // 裸 localhost / 127.0.0.1 缺少核实标记时一律按未核实（真机）处理。
        if hasExplicitLoopbackTrue {
            return .provenLoopback(host: hostCandidates.first.map { AIUntrustedData.sanitizedText($0, maximumBytes: 128) })
        }

        return .unverified(host: extractHostString(object), reason: "unverified_target_treated_as_real_robot")
    }

    private static func extractHostString(_ object: [String: AIJSON]) -> String? {
        extractAllHostStrings(object).first.map { AIUntrustedData.sanitizedText($0, maximumBytes: 128) }
    }

    private static func extractAllHostStrings(_ object: [String: AIJSON]) -> [String] {
        var found: [String] = []
        let keys = ["host", "target", "peer", "address", "robotHost", "configuredHost"]
        for key in keys {
            if let text = object[key]?.stringValue {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { found.append(trimmed) }
            }
        }
        if let targetObj = object["target"]?.objectValue {
            for key in ["host", "peer", "address"] {
                if let text = targetObj[key]?.stringValue {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { found.append(trimmed) }
                }
            }
        }
        return found
    }

    // MARK: 策略文件只读检查与 Phase 4A 规则核验

    private struct PolicyFinding {
        let kind: String
        let message: String
        let details: AIJSON
    }

    private struct PolicyEvaluation {
        let detailsJSON: AIJSON
        let criticalFailure: (code: AIErrorCode, message: String, detail: String?)?
        let bench4aViolations: [PolicyFinding]
        let bench4aWarnings: [PolicyFinding]
        let disallowsRealRobotEnable: Bool
        let safeBoundsOk: Bool
        let requestedLevel: String
        let effectiveLevel: String
        let requestedAllowRealRobot: Bool
        let effectiveAllowRealRobot: Bool
        let requestedRequirePerEnableApproval: Bool
        let requestedAllowRestartRobotCode: Bool
        let requestedAllowRebootRoboRIO: Bool
        let requestedLeaseIntervalSeconds: Double
        let requestedIdleRevokeSeconds: Double
        let requestedMaxEnableDurationSeconds: Double
        let requestedMaxStickMagnitude: Double
    }

    private static func inspectPolicy(
        explicitFlagPath: String?,
        bench4a: Bool,
        environment: (String) -> String?,
        fileManager: FileManager
    ) -> PolicyEvaluation {
        let envRaw = environment(AIPolicyFile.pathEnvironment)
        let envPath = envRaw.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : (value as NSString).expandingTildeInPath
        }

        let pathSource: String
        let targetPath: String
        if let explicitFlagPath {
            pathSource = "flag"
            targetPath = (explicitFlagPath as NSString).expandingTildeInPath
        } else if let envPath {
            pathSource = "env"
            targetPath = envPath
        } else {
            pathSource = "default"
            targetPath = AIPolicyFile.defaultPath(fileManager: fileManager, environment: environment)
        }

        let loaded = AIPolicyFile.load(path: targetPath, fileManager: fileManager)

        // 显式指定了 --policy 或环境变量但文件缺失：fail-closed，不静默回落默认策略
        if pathSource != "default", loaded.source == .default {
            let fallback = AIPolicyFile.failedClosed
            let details = policyDetailsJSON(
                source: AIPolicyFile.Source.failedClosed.rawValue,
                path: targetPath,
                pathSource: pathSource,
                effectivePolicy: fallback,
                requestedPolicy: nil,
                clampedToCeiling: false,
                defect: "policy_file_not_found"
            )
            return PolicyEvaluation(
                detailsJSON: details,
                criticalFailure: (.notFound, "policy_file_not_found", nil),
                bench4aViolations: [PolicyFinding(kind: "policy_file_not_found", message: "specified policy file does not exist", details: [:])],
                bench4aWarnings: [],
                disallowsRealRobotEnable: false,
                safeBoundsOk: false,
                requestedLevel: fallback.level.rawValue,
                effectiveLevel: fallback.level.rawValue,
                requestedAllowRealRobot: false,
                effectiveAllowRealRobot: false,
                requestedRequirePerEnableApproval: fallback.guardrails.requirePerEnableApproval,
                requestedAllowRestartRobotCode: false,
                requestedAllowRebootRoboRIO: false,
                requestedLeaseIntervalSeconds: fallback.guardrails.leaseIntervalSeconds,
                requestedIdleRevokeSeconds: fallback.guardrails.idleRevokeSeconds,
                requestedMaxEnableDurationSeconds: fallback.guardrails.maxEnableDurationSeconds,
                requestedMaxStickMagnitude: fallback.guardrails.maxStickMagnitude
            )
        }

        if loaded.source == .failedClosed {
            let defect = loaded.defect ?? "policy_file_invalid"
            let code = policyFailureCode(for: defect)
            let details = policyDetailsJSON(
                source: loaded.source.rawValue,
                path: targetPath,
                pathSource: pathSource,
                effectivePolicy: loaded.policy,
                requestedPolicy: nil,
                clampedToCeiling: false,
                defect: defect
            )
            return PolicyEvaluation(
                detailsJSON: details,
                criticalFailure: (code, defect, nil),
                bench4aViolations: [PolicyFinding(kind: defect, message: "policy file failed validation", details: [:])],
                bench4aWarnings: [],
                disallowsRealRobotEnable: false,
                safeBoundsOk: false,
                requestedLevel: loaded.policy.level.rawValue,
                effectiveLevel: loaded.policy.level.rawValue,
                requestedAllowRealRobot: loaded.policy.guardrails.allowRealRobot,
                effectiveAllowRealRobot: loaded.policy.guardrails.allowRealRobot,
                requestedRequirePerEnableApproval: loaded.policy.guardrails.requirePerEnableApproval,
                requestedAllowRestartRobotCode: loaded.policy.guardrails.allowRestartRobotCode,
                requestedAllowRebootRoboRIO: loaded.policy.guardrails.allowRebootRoboRIO,
                requestedLeaseIntervalSeconds: loaded.policy.guardrails.leaseIntervalSeconds,
                requestedIdleRevokeSeconds: loaded.policy.guardrails.idleRevokeSeconds,
                requestedMaxEnableDurationSeconds: loaded.policy.guardrails.maxEnableDurationSeconds,
                requestedMaxStickMagnitude: loaded.policy.guardrails.maxStickMagnitude
            )
        }

        // 只读解码原始策略文件（在 AIHeadlessCeiling.clamp 之前），确保 --bench-4a 能抓出越权声明
        var requestedPolicy: AIPolicy?
        var clampedToCeiling = false
        let targetURL = URL(fileURLWithPath: targetPath)
        if loaded.source == .file, !AISafePath.isSymbolicLink(targetURL), AISafePath.isRegularFile(targetURL),
           let rawData = fileManager.contents(atPath: targetPath),
           case .success(let decoded) = AIPolicyFile.decode(rawData) {
            requestedPolicy = decoded
            clampedToCeiling = !AIHeadlessCeiling.isWithinCeiling(decoded)
        }

        let effective = loaded.policy
        let inspected = requestedPolicy ?? effective
        let rules = inspected.guardrails

        var violations: [PolicyFinding] = []
        var warnings: [PolicyFinding] = []
        var disallowsRealRobotEnable = true
        var safeBoundsOk = true

        if bench4a {
            // (a) 用合成的非回环真机目标逐模式校验：真机使能必须被拒绝（不得放行，也不得在 4A 开放真机使能）
            let realTarget = AIPolicyTarget(host: "10.0.0.2")
            let probeDuration = rules.maxEnableDurationSeconds > 0
                ? min(1.0, rules.maxEnableDurationSeconds)
                : 1.0
            var allowsUnapprovedEnable = false
            var permitsApprovalEnable = false
            for mode in AIRobotMode.allCases {
                let decision = inspected.evaluate(.enable(mode: mode, target: realTarget, duration: probeDuration))
                switch decision {
                case .allowed:
                    allowsUnapprovedEnable = true
                case .requiresApproval:
                    permitsApprovalEnable = true
                case .denied:
                    break
                }
            }
            if allowsUnapprovedEnable {
                disallowsRealRobotEnable = false
                violations.append(PolicyFinding(
                    kind: "policy_allows_unapproved_real_robot_enable",
                    message: "policy allows unapproved real-robot enable",
                    details: ["level": .string(inspected.level.rawValue), "allowRealRobot": .bool(rules.allowRealRobot),
                              "requirePerEnableApproval": .bool(rules.requirePerEnableApproval)]
                ))
            } else if permitsApprovalEnable {
                disallowsRealRobotEnable = false
                violations.append(PolicyFinding(
                    kind: "policy_permits_real_robot_enable_in_bench_4a",
                    message: "policy permits real-robot enable (Phase 4A requires strictly read-only dry-run)",
                    details: ["level": .string(inspected.level.rawValue), "allowRealRobot": .bool(rules.allowRealRobot)]
                ))
            }

            // (b) 档位不得超出 simOnly（fullAccess / benchTuning / askBeforeAct 均超过 4A 与无头天花板）
            if inspected.level > .simOnly {
                disallowsRealRobotEnable = false
                violations.append(PolicyFinding(
                    kind: "policy_level_exceeds_bench_4a",
                    message: "policy level '\(inspected.level.rawValue)' is too permissive for Phase 4A read-only preflight",
                    details: ["requestedLevel": .string(inspected.level.rawValue), "maximumLevel": "simOnly"]
                ))
            } else if inspected.level == .simOnly {
                warnings.append(PolicyFinding(
                    kind: "policy_level_sim_only_for_bench_4a",
                    message: "policy level is simOnly (loopback-only); Phase 4A real-robot dry-run uses off or readOnly",
                    details: ["requestedLevel": .string(inspected.level.rawValue)]
                ))
            }

            // (c) 真机标志：仅 readOnly 下允许为 NT4 只读开启（§2Q-1 两种状态各测一次），其余档位一律拒收
            if rules.allowRealRobot {
                if inspected.level == .readOnly {
                    warnings.append(PolicyFinding(
                        kind: "read_only_real_robot_nt4_read_enabled",
                        message: "readOnly policy enables allowRealRobot for NT4 read-only inspection; control remains denied",
                        details: ["level": "readOnly", "allowRealRobot": true]
                    ))
                } else {
                    disallowsRealRobotEnable = false
                    violations.append(PolicyFinding(
                        kind: "policy_allows_real_robot",
                        message: "policy enables allowRealRobot outside readOnly level",
                        details: ["level": .string(inspected.level.rawValue), "allowRealRobot": true]
                    ))
                }
            }

            // (d) 逐次真机使能审批与高危维护操作底线
            if !rules.requirePerEnableApproval {
                disallowsRealRobotEnable = false
                violations.append(PolicyFinding(
                    kind: "policy_disables_per_enable_approval",
                    message: "policy disables requirePerEnableApproval",
                    details: ["requirePerEnableApproval": false]
                ))
            }
            if rules.allowRestartRobotCode {
                disallowsRealRobotEnable = false
                violations.append(PolicyFinding(
                    kind: "policy_allows_restart_robot_code",
                    message: "policy enables allowRestartRobotCode in Phase 4A preflight",
                    details: ["allowRestartRobotCode": true]
                ))
            }
            if rules.allowRebootRoboRIO {
                disallowsRealRobotEnable = false
                violations.append(PolicyFinding(
                    kind: "policy_allows_reboot_roborio",
                    message: "policy enables allowRebootRoboRIO in Phase 4A preflight",
                    details: ["allowRebootRoboRIO": true]
                ))
            }

            // (e) 只读 / 关闭档位不得携带控制类护栏（防止提档或混配残留风险）
            if inspected.level <= .readOnly {
                if rules.maxEnableDurationSeconds > 0 {
                    safeBoundsOk = false
                    violations.append(PolicyFinding(
                        kind: "policy_nonzero_enable_duration_in_read_only",
                        message: "read-only/off policy must have maxEnableDurationSeconds == 0",
                        details: ["maxEnableDurationSeconds": .double(rules.maxEnableDurationSeconds)]
                    ))
                }
                if rules.maxStickMagnitude > 0 {
                    safeBoundsOk = false
                    violations.append(PolicyFinding(
                        kind: "policy_nonzero_stick_magnitude_in_read_only",
                        message: "read-only/off policy must have maxStickMagnitude == 0",
                        details: ["maxStickMagnitude": .double(rules.maxStickMagnitude)]
                    ))
                }
                if rules.allowVirtualInput || rules.allowNT4Write {
                    disallowsRealRobotEnable = false
                    violations.append(PolicyFinding(
                        kind: "policy_control_guardrail_enabled_in_read_only",
                        message: "read-only/off policy must not enable allowVirtualInput or allowNT4Write",
                        details: ["allowVirtualInput": .bool(rules.allowVirtualInput), "allowNT4Write": .bool(rules.allowNT4Write)]
                    ))
                }
                if !rules.allowedModes.isEmpty {
                    disallowsRealRobotEnable = false
                    violations.append(PolicyFinding(
                        kind: "policy_allowed_modes_non_empty_in_read_only",
                        message: "read-only/off policy must have empty allowedModes",
                        details: [
                            "allowedModes": .array(AIRobotMode.allCases.filter { rules.allowedModes.contains($0) }.map { .string($0.rawValue) }),
                        ]
                    ))
                }
            } else if inspected.level == .simOnly && rules.maxEnableDurationSeconds > bench4aMaxSimEnableDurationSeconds {
                safeBoundsOk = false
                violations.append(PolicyFinding(
                    kind: "policy_enable_duration_exceeds_safe_bound",
                    message: "maxEnableDurationSeconds (\(rules.maxEnableDurationSeconds)s) exceeds safe bound (\(bench4aMaxSimEnableDurationSeconds)s)",
                    details: [
                        "maxEnableDurationSeconds": .double(rules.maxEnableDurationSeconds),
                        "maximumAllowedSeconds": .double(bench4aMaxSimEnableDurationSeconds),
                    ]
                ))
            }

            // (f) 租约续约周期（死人开关 / 看门狗）与空闲自动撤权安全边界
            if !rules.leaseIntervalSeconds.isFinite
                || rules.leaseIntervalSeconds < AIGuardrails.minimumLeaseIntervalSeconds
                || rules.leaseIntervalSeconds > bench4aMaxLeaseIntervalSeconds {
                safeBoundsOk = false
                violations.append(PolicyFinding(
                    kind: "policy_lease_interval_exceeds_safe_bound",
                    message: "leaseIntervalSeconds (\(rules.leaseIntervalSeconds)s) exceeds safe dead-man switch bound (\(AIGuardrails.minimumLeaseIntervalSeconds)...\(bench4aMaxLeaseIntervalSeconds)s)",
                    details: [
                        "leaseIntervalSeconds": .double(rules.leaseIntervalSeconds),
                        "minimumAllowedSeconds": .double(AIGuardrails.minimumLeaseIntervalSeconds),
                        "maximumAllowedSeconds": .double(bench4aMaxLeaseIntervalSeconds),
                    ]
                ))
            }
            if !rules.idleRevokeSeconds.isFinite
                || rules.idleRevokeSeconds < AIGuardrails.minimumIdleRevokeSeconds
                || rules.idleRevokeSeconds > bench4aMaxIdleRevokeSeconds {
                safeBoundsOk = false
                violations.append(PolicyFinding(
                    kind: "policy_idle_revoke_exceeds_safe_bound",
                    message: "idleRevokeSeconds (\(rules.idleRevokeSeconds)s) exceeds safe idle-revoke bound (\(AIGuardrails.minimumIdleRevokeSeconds)...\(bench4aMaxIdleRevokeSeconds)s)",
                    details: [
                        "idleRevokeSeconds": .double(rules.idleRevokeSeconds),
                        "minimumAllowedSeconds": .double(AIGuardrails.minimumIdleRevokeSeconds),
                        "maximumAllowedSeconds": .double(bench4aMaxIdleRevokeSeconds),
                    ]
                ))
            }
        }

        let details = policyDetailsJSON(
            source: loaded.source.rawValue,
            path: targetPath,
            pathSource: pathSource,
            effectivePolicy: effective,
            requestedPolicy: requestedPolicy,
            clampedToCeiling: clampedToCeiling,
            defect: nil
        )
        return PolicyEvaluation(
            detailsJSON: details,
            criticalFailure: nil,
            bench4aViolations: violations,
            bench4aWarnings: warnings,
            disallowsRealRobotEnable: disallowsRealRobotEnable,
            safeBoundsOk: safeBoundsOk,
            requestedLevel: inspected.level.rawValue,
            effectiveLevel: effective.level.rawValue,
            requestedAllowRealRobot: rules.allowRealRobot,
            effectiveAllowRealRobot: effective.guardrails.allowRealRobot,
            requestedRequirePerEnableApproval: rules.requirePerEnableApproval,
            requestedAllowRestartRobotCode: rules.allowRestartRobotCode,
            requestedAllowRebootRoboRIO: rules.allowRebootRoboRIO,
            requestedLeaseIntervalSeconds: rules.leaseIntervalSeconds,
            requestedIdleRevokeSeconds: rules.idleRevokeSeconds,
            requestedMaxEnableDurationSeconds: rules.maxEnableDurationSeconds,
            requestedMaxStickMagnitude: rules.maxStickMagnitude
        )
    }

    private static func policyFailureCode(for defect: String) -> AIErrorCode {
        switch defect {
        case "policy_file_is_symbolic_link", "policy_file_not_regular", "policy_file_unreadable":
            return .ioError
        case "policy_file_not_found":
            return .notFound
        default:
            return .corruptFile
        }
    }

    private static func policyDetailsJSON(
        source: String,
        path: String,
        pathSource: String,
        effectivePolicy: AIPolicy,
        requestedPolicy: AIPolicy?,
        clampedToCeiling: Bool,
        defect: String?
    ) -> AIJSON {
        let inspected = requestedPolicy ?? effectivePolicy
        let rules = inspected.guardrails
        let effectiveRules = effectivePolicy.guardrails
        return [
            "source": .string(source),
            "path": .string(path),
            "pathSource": .string(pathSource),
            "effectiveLevel": .string(effectivePolicy.level.rawValue),
            "requestedLevel": .string(inspected.level.rawValue),
            "ceiling": .string(AIHeadlessCeiling.name(for: AIHeadlessCeiling.maximumLevel)),
            "clampedToCeiling": .bool(clampedToCeiling),
            "allowRealRobot": .bool(effectiveRules.allowRealRobot),
            "requestedAllowRealRobot": .bool(rules.allowRealRobot),
            "requirePerEnableApproval": .bool(rules.requirePerEnableApproval),
            "maxEnableDurationSeconds": .double(rules.maxEnableDurationSeconds),
            "leaseIntervalSeconds": .double(rules.leaseIntervalSeconds),
            "idleRevokeSeconds": .double(rules.idleRevokeSeconds),
            "maxStickMagnitude": .double(rules.maxStickMagnitude),
            "allowedModes": .array(AIRobotMode.allCases.filter { rules.allowedModes.contains($0) }.map { .string($0.rawValue) }),
            "allowVirtualInput": .bool(rules.allowVirtualInput),
            "allowNT4Write": .bool(rules.allowNT4Write),
            "allowRestartRobotCode": .bool(rules.allowRestartRobotCode),
            "allowRebootRoboRIO": .bool(rules.allowRebootRoboRIO),
            "defect": defect.map(AIJSON.string) ?? .null,
        ]
    }
}

extension AICLI {
    static func commandAuditVerify(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        AICLIAuditVerify.run(invocation, context, out)
    }
}
