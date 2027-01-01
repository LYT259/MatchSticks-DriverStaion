import Foundation

// MARK: - AI CLI 只读会话安全与调参汇总报告（audit summary 子命令，Phase 4A/4B 导师审阅）
//
// 严格只读：
// - 完整性校验、文件路径解析、符号链接/非常规文件/体积上限拒绝及策略校验均复用 AICLIAuditVerify.verify；
// - 绝不实例化 AIAuditLog（其初始化会创建目录、锁文件并向残缺尾行补写换行）；
// - 绝不连接机器人、不打开任何 IPC / NT4 套接字，不调用任何 C 套接字 API（满足 socketCompatBoundary）；
// - 绝不修改、创建或删除任何审计日志、策略文件或辅助锁文件；
// - 损坏或篡改的审计日志必须 fail-closed 返回非零退出码并在文本 / Markdown / JSON 中输出明确完整性失败警示；
// - 诚实区分「审计证据已证实的软件记录」与「仍须实体台架验证的物理安全项」，绝不虚报硬件已通过；
// - 不使用 tr()（满足 localizationSourceCoverage），保持稳定英文输出与 JSON 契约。

public enum AICLISessionReport {
    public static let reportVersion: Int64 = 1
    public static let maximumFileBytes: Int64 = AICLIAuditVerify.maximumFileBytes
    public static let maximumLineBytes: Int = AICLIAuditVerify.maximumLineBytes
    public static let maximumReportedSessions: Int = 256
    public static let maximumTopDenialReasons: Int = 10
    public static let maximumReportedRealRobotEnables: Int = 64
    private static let readChunkBytes: Int = 65_536

    // Phase 4B 暂定护栏上界（直接取自 AIGuardrails.preset(for: .benchTuning) 与 AICLIAuditVerify，对齐 docs/bench-checklist.md §2Q-4）
    public static let phase4bProvisionalMaxEnableDurationSeconds: TimeInterval = AIGuardrails.preset(for: .benchTuning).maxEnableDurationSeconds
    public static let phase4bProvisionalMaxStickMagnitude: Double = AIGuardrails.preset(for: .benchTuning).maxStickMagnitude
    public static let phase4bProvisionalLeaseIntervalSeconds: TimeInterval = AIGuardrails.preset(for: .benchTuning).leaseIntervalSeconds
    public static let phase4bProvisionalMaxLeaseIntervalSeconds: TimeInterval = AICLIAuditVerify.bench4aMaxLeaseIntervalSeconds
    public static let phase4bProvisionalMaxIdleRevokeSeconds: TimeInterval = AICLIAuditVerify.bench4aMaxIdleRevokeSeconds

    public static let hardwareVerificationNotice =
        "Audit logs and policy files are software evidence only. They cannot verify physical hardware safety, wheels-off bench setup, NI packet wire clamping, or real E-stop/watchdog stop latency; physical bench verification per docs/bench-checklist.md §2Q-0..§2Q-4 is still required."

    public enum OutputFormat: String, Sendable, Equatable, CaseIterable {
        case text
        case markdown
        case json
    }

    public struct IntegritySection: Sendable, Equatable {
        public let ok: Bool
        public let verdict: AICLIAuditVerify.Verdict
        public let banner: String
        public let failureCode: String?
        public let failureMessage: String?
        public let failureDetail: String?
        public let anomalies: [AICLIAuditVerify.Anomaly]
        public let totalAnomalies: Int64
        public let errorAnomalies: Int64
        public let warningAnomalies: Int64
        public let anomaliesTruncated: Bool

        public var json: AIJSON {
            [
                "ok": .bool(ok),
                "verdict": .string(verdict.rawValue),
                "banner": .string(banner),
                "failureCode": failureCode.map(AIJSON.string) ?? .null,
                "failureMessage": failureMessage.map(AIJSON.string) ?? .null,
                "failureDetail": failureDetail.map(AIJSON.string) ?? .null,
                "anomalies": .array(anomalies.map(\.json)),
                "anomalyCounts": [
                    "total": .int(totalAnomalies),
                    "errors": .int(errorAnomalies),
                    "warnings": .int(warningAnomalies),
                    "truncated": .bool(anomaliesTruncated),
                ],
            ]
        }
    }

    public struct TimeSpan: Sendable, Equatable {
        public let earliestEpoch: Double
        public let latestEpoch: Double
        public let earliestUTC: String
        public let latestUTC: String
        public let durationSeconds: Double

        public var json: AIJSON {
            [
                "earliestEpoch": .double(earliestEpoch),
                "latestEpoch": .double(latestEpoch),
                "earliestUTC": .string(earliestUTC),
                "latestUTC": .string(latestUTC),
                "durationSeconds": .double(durationSeconds),
            ]
        }
    }

    public struct EnableFinding: Sendable, Equatable {
        public let line: Int64
        public let sequence: Int64?
        public let session: String
        public let action: String
        public let decision: String
        public let targetHost: String?
        public let classification: String
        public let durationSeconds: Double?

        public var json: AIJSON {
            [
                "line": .int(line),
                "sequence": sequence.map(AIJSON.int) ?? .null,
                "session": .string(session),
                "action": .string(action),
                "decision": .string(decision),
                "targetHost": targetHost.map(AIJSON.string) ?? .null,
                "classification": .string(classification),
                "durationSeconds": durationSeconds.map(AIJSON.double) ?? .null,
            ]
        }
    }

    public struct EnableMetrics: Sendable, Equatable {
        public let totalAttempts: Int64
        public let allowedTotal: Int64
        public let deniedTotal: Int64
        public let failedTotal: Int64
        public let approvedVerifiedLoopback: Int64
        public let approvedRealRobot: Int64
        public let approvedExplicitRealRobot: Int64
        public let approvedUnverifiedRealRobot: Int64
        public let deniedRealRobot: Int64
        public let deniedVerifiedLoopback: Int64
        public let failedRealRobot: Int64
        public let failedVerifiedLoopback: Int64
        public let leaseRenewalsAllowed: Int64
        public let leaseRenewalsDenied: Int64
        public let leaseRenewalsRealRobot: Int64
        public let maxObservedEnableDurationSeconds: Double?
        public let maxRequestedEnableDurationSeconds: Double?
        public let realRobotFindings: [EnableFinding]
        public let realRobotFindingsTruncated: Bool

        public var json: AIJSON {
            [
                "totalAttempts": .int(totalAttempts),
                "allowedTotal": .int(allowedTotal),
                "deniedTotal": .int(deniedTotal),
                "failedTotal": .int(failedTotal),
                "approvedVerifiedLoopback": .int(approvedVerifiedLoopback),
                "approvedRealRobot": .int(approvedRealRobot),
                "approvedExplicitRealRobot": .int(approvedExplicitRealRobot),
                "approvedUnverifiedRealRobot": .int(approvedUnverifiedRealRobot),
                "deniedRealRobot": .int(deniedRealRobot),
                "deniedVerifiedLoopback": .int(deniedVerifiedLoopback),
                "failedRealRobot": .int(failedRealRobot),
                "failedVerifiedLoopback": .int(failedVerifiedLoopback),
                "leaseRenewalsAllowed": .int(leaseRenewalsAllowed),
                "leaseRenewalsDenied": .int(leaseRenewalsDenied),
                "leaseRenewalsRealRobot": .int(leaseRenewalsRealRobot),
                "maxObservedEnableDurationSeconds": maxObservedEnableDurationSeconds.map(AIJSON.double) ?? .null,
                "maxRequestedEnableDurationSeconds": maxRequestedEnableDurationSeconds.map(AIJSON.double) ?? .null,
                "realRobotFindings": .array(realRobotFindings.map(\.json)),
                "realRobotFindingsTruncated": .bool(realRobotFindingsTruncated),
            ]
        }
    }

    public struct InputMetrics: Sendable, Equatable {
        public let virtualInputAllowed: Int64
        public let virtualInputDenied: Int64
        public let maxObservedStickMagnitude: Double?
        public let maxRequestedStickMagnitude: Double?
        public let nt4WriteAllowed: Int64
        public let nt4WriteDenied: Int64
        public let otherControlRealRobotAllowed: Int64
        public let maintenanceAllowed: Int64
        public let maintenanceDenied: Int64
        public let permanentlyAbsentDenied: Int64
        public let permanentlyAbsentAllowed: Int64

        public var json: AIJSON {
            [
                "virtualInputAllowed": .int(virtualInputAllowed),
                "virtualInputDenied": .int(virtualInputDenied),
                "maxObservedStickMagnitude": maxObservedStickMagnitude.map(AIJSON.double) ?? .null,
                "maxRequestedStickMagnitude": maxRequestedStickMagnitude.map(AIJSON.double) ?? .null,
                "nt4WriteAllowed": .int(nt4WriteAllowed),
                "nt4WriteDenied": .int(nt4WriteDenied),
                "otherControlRealRobotAllowed": .int(otherControlRealRobotAllowed),
                "maintenanceAllowed": .int(maintenanceAllowed),
                "maintenanceDenied": .int(maintenanceDenied),
                "permanentlyAbsentDenied": .int(permanentlyAbsentDenied),
                "permanentlyAbsentAllowed": .int(permanentlyAbsentAllowed),
            ]
        }
    }

    public struct SafetyEventMetrics: Sendable, Equatable {
        public let watchdogEvents: Int64
        public let leaseEvents: Int64
        public let leaseExpired: Int64
        public let leaseMaxDurationReached: Int64
        public let leaseRevoked: Int64
        public let leaseReleased: Int64
        public let idleRevoked: Int64
        public let realRobotLeaseEvents: Int64
        public let estopEvents: Int64
        public let humanOverrideEvents: Int64
        public let abortEvents: Int64
        public let safetyGateBlocks: Int64
        public let circuitBreakerEvents: Int64
        public let approvalRequests: Int64
        public let approvalRejections: Int64

        public var json: AIJSON {
            [
                "watchdogEvents": .int(watchdogEvents),
                "leaseEvents": .int(leaseEvents),
                "leaseExpired": .int(leaseExpired),
                "leaseMaxDurationReached": .int(leaseMaxDurationReached),
                "leaseRevoked": .int(leaseRevoked),
                "leaseReleased": .int(leaseReleased),
                "idleRevoked": .int(idleRevoked),
                "realRobotLeaseEvents": .int(realRobotLeaseEvents),
                "estopEvents": .int(estopEvents),
                "humanOverrideEvents": .int(humanOverrideEvents),
                "abortEvents": .int(abortEvents),
                "safetyGateBlocks": .int(safetyGateBlocks),
                "circuitBreakerEvents": .int(circuitBreakerEvents),
                "approvalRequests": .int(approvalRequests),
                "approvalRejections": .int(approvalRejections),
            ]
        }
    }

    public struct DenialReasonCount: Sendable, Equatable {
        public let reason: String
        public let errorCode: String?
        public let count: Int64

        public var json: AIJSON {
            [
                "reason": .string(reason),
                "errorCode": errorCode.map(AIJSON.string) ?? .null,
                "count": .int(count),
            ]
        }
    }

    public struct SessionMetrics: Sendable, Equatable {
        public let totalLines: Int64
        public let validEntries: Int64
        public let invalidLines: Int64
        public let blankLines: Int64
        public let truncatedTrailingLine: Bool
        public let sessionCount: Int64
        public let clientSessionCount: Int64
        public let sessionIDs: [String]
        public let sessionIDsTruncated: Bool
        public let sequenceRange: AICLIAuditVerify.SequenceRange?
        public let timeSpan: TimeSpan?
        public let actionCounts: [String: Int64]
        public let decisionCounts: [String: Int64]
        public let abortedEntries: Int64
        public let errorCodeCounts: [String: Int64]
        public let enables: EnableMetrics
        public let inputs: InputMetrics
        public let safetyEvents: SafetyEventMetrics
        public let topDenialReasons: [DenialReasonCount]
        public let uniqueDenialReasonCount: Int64
        public let deniedControlAttempts: Int64

        public var json: AIJSON {
            var decisionsWithAborted: [String: AIJSON] = decisionCounts.mapValues(AIJSON.int)
            decisionsWithAborted["aborted"] = .int(abortedEntries)
            return [
                "totalLines": .int(totalLines),
                "validEntries": .int(validEntries),
                "invalidLines": .int(invalidLines),
                "blankLines": .int(blankLines),
                "truncatedTrailingLine": .bool(truncatedTrailingLine),
                "sessionCount": .int(sessionCount),
                "clientSessionCount": .int(clientSessionCount),
                "sessionIDs": .array(sessionIDs.map(AIJSON.string)),
                "sessionIDsTruncated": .bool(sessionIDsTruncated),
                "sequenceRange": sequenceRange?.json ?? .null,
                "timeSpan": timeSpan?.json ?? .null,
                "actionCounts": .object(actionCounts.mapValues(AIJSON.int)),
                "decisionCounts": .object(decisionCounts.mapValues(AIJSON.int)),
                "decisions": .object(decisionsWithAborted),
                "abortedEntries": .int(abortedEntries),
                "errorCodeCounts": .object(errorCodeCounts.mapValues(AIJSON.int)),
                "enables": enables.json,
                "inputs": inputs.json,
                "safetyEvents": safetyEvents.json,
                "topDenialReasons": .array(topDenialReasons.map(\.json)),
                "uniqueDenialReasonCount": .int(uniqueDenialReasonCount),
                "deniedControlAttempts": .int(deniedControlAttempts),
            ]
        }
    }

    public struct ReadinessItem: Sendable, Equatable {
        public let id: String
        public let section: String
        public let title: String
        public let status: String
        public let provenByAudit: Bool
        public let requiresPhysicalBench: Bool
        public let detail: String

        public var json: AIJSON {
            [
                "id": .string(id),
                "section": .string(section),
                "title": .string(title),
                "status": .string(status),
                "provenByAudit": .bool(provenByAudit),
                "requiresPhysicalBench": .bool(requiresPhysicalBench),
                "detail": .string(detail),
            ]
        }
    }

    public struct PhaseReadiness: Sendable, Equatable {
        public let section: String
        public let title: String
        public let auditReadiness: String
        public let hardwareVerified: Bool
        public let items: [ReadinessItem]

        public var json: AIJSON {
            [
                "section": .string(section),
                "title": .string(title),
                "auditReadiness": .string(auditReadiness),
                "hardwareVerified": .bool(hardwareVerified),
                "items": .array(items.map(\.json)),
            ]
        }
    }

    public struct ReadinessDigest: Sendable, Equatable {
        public let hardwareVerified: Bool
        public let hardwareVerificationNotice: String
        public let phase4a: PhaseReadiness
        public let phase4b: PhaseReadiness

        public var json: AIJSON {
            [
                "hardwareVerified": .bool(hardwareVerified),
                "hardwareVerificationNotice": .string(hardwareVerificationNotice),
                "phase4a": phase4a.json,
                "phase4b": phase4b.json,
            ]
        }
    }

    public struct Report: Sendable, Equatable {
        public let reportVersion: Int64
        public let readOnly: Bool
        public let verdict: AICLIAuditVerify.Verdict
        public let integrity: IntegritySection
        public let file: AICLIAuditVerify.FileSummary
        public let policy: AIJSON?
        public let metrics: SessionMetrics
        public let readiness: ReadinessDigest

        public var json: AIJSON {
            [
                "reportVersion": .int(reportVersion),
                "readOnly": .bool(readOnly),
                "verdict": .string(verdict.rawValue),
                "integrityOk": .bool(integrity.ok),
                "integrity": integrity.json,
                "file": file.json,
                "policy": policy ?? .null,
                "metrics": metrics.json,
                "readiness": readiness.json,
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

    // 动作分类表（对齐 AICLIAuditVerify 与 AIIPCProtocol）
    private static let enableInitiatingActions: Set<String> = [
        "enable", "practice.start", "run.step", "run-step", "robot.enable", "arm",
    ]
    private static let maintenanceActions: Set<String> = [
        "robot.restartCode", "robot.reboot", "robot.restart-code", "robot.reboot-roborio", "restart", "reboot",
    ]
    private static let otherControlActions: Set<String> = [
        "mode.set", "input.set", "nt.set", "nt4.write",
    ]
    private static let nt4WriteActions: Set<String> = [
        "nt.set", "nt4.write",
    ]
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

        let hasJsonFlag = invocation.flags.contains("json")
        let format: OutputFormat
        if let rawFormat = invocation.values["format"] {
            let trimmed = rawFormat.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let parsed = OutputFormat(rawValue: rawFormat) else {
                return out.fail(AICLI.Failure(code: .invalidArgument, message: "invalid_format"))
            }
            if hasJsonFlag && parsed != .json {
                return out.fail(AICLI.Failure(code: .invalidArgument, message: "conflicting_format_options"))
            }
            format = parsed
        } else {
            format = hasJsonFlag ? .json : .text
        }

        let outcome = summarize(
            filePath: fileFlag,
            policyPath: policyFlag,
            environment: context.environment
        )

        switch format {
        case .json:
            if let code = outcome.failureCode, let message = outcome.failureMessage {
                let failure = AICLI.Failure(code: code, message: message, detail: outcome.failureDetail)
                return out.fail(failure, data: ["result": outcome.report.json])
            }
            return out.succeed(outcome.report.json)

        case .text:
            emitMultiLine(renderText(outcome), to: context.stdout)
            if let code = outcome.failureCode, let message = outcome.failureMessage {
                emitDiagnosticError(code: code, message: message, detail: outcome.failureDetail, to: context.stderr)
                return code.exitCode
            }
            return 0

        case .markdown:
            emitMultiLine(renderMarkdown(outcome), to: context.stdout)
            if let code = outcome.failureCode, let message = outcome.failureMessage {
                emitDiagnosticError(code: code, message: message, detail: outcome.failureDetail, to: context.stderr)
                return code.exitCode
            }
            return 0
        }
    }

    private static func emitMultiLine(_ text: String, to stdout: (String) -> Void) {
        let normalized = text.hasSuffix("\n") ? String(text.dropLast()) : text
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            stdout(String(line) + "\n")
        }
    }

    private static func emitDiagnosticError(
        code: AIErrorCode,
        message: String,
        detail: String?,
        to stderr: (String) -> Void
    ) {
        var line = "\(AICLI.name): \(code.rawValue): \(sanitizeSingleLine(message, maximumBytes: 256))"
        if let detail, !detail.isEmpty {
            line += " (\(sanitizeSingleLine(detail, maximumBytes: 256)))"
        }
        stderr(line)
    }

    // MARK: 核心只读汇总流程

    public static func summarize(
        filePath: String?,
        policyPath: String? = nil,
        maximumFileBytes limitBytes: Int64 = AICLISessionReport.maximumFileBytes,
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
        fileManager: FileManager = .default
    ) -> Outcome {
        let effectiveMaxBytes = min(max(1, limitBytes), AICLIAuditVerify.maximumFileBytes)

        // 当调用方指定了更窄的体积上限时，先只读检查文件大小（不跟随符号链接），保持与 AICLIAuditVerify 同口径 fail-closed
        if effectiveMaxBytes < AICLIAuditVerify.maximumFileBytes {
            let resolved = resolveAuditFilePath(explicitFlagPath: filePath, environment: environment, fileManager: fileManager)
            let url = URL(fileURLWithPath: resolved.path)
            if !AISafePath.isSymbolicLink(url),
               fileManager.fileExists(atPath: url.path),
               AISafePath.isRegularFile(url),
               let attrs = try? fileManager.attributesOfItem(atPath: url.path),
               let sizeNumber = attrs[.size] as? NSNumber,
               sizeNumber.int64Value > effectiveMaxBytes {
                let byteCount = sizeNumber.int64Value
                let detail = "file size \(byteCount) exceeds limit \(effectiveMaxBytes)"
                let policyJSON: AIJSON? = policyPath.map {
                    inspectPolicyOnly(explicitFlagPath: $0, environment: environment, fileManager: fileManager)
                }
                let anomaly = AICLIAuditVerify.Anomaly(
                    kind: "audit_file_too_large",
                    severity: .error,
                    line: nil,
                    message: detail
                )
                let fileSummary = AICLIAuditVerify.FileSummary(
                    path: resolved.path,
                    pathSource: resolved.source,
                    exists: true,
                    byteCount: byteCount,
                    empty: false,
                    trailingNewlinePresent: false
                )
                return buildFailureOutcome(
                    file: fileSummary,
                    policy: policyJSON,
                    code: .exceededLimit,
                    message: "audit_file_too_large",
                    detail: detail,
                    anomalies: [anomaly]
                )
            }
        }

        // 1. 复用 AICLIAuditVerify 的严格只读扫描与策略核验（绝不实例化 AIAuditLog、绝不建锁或补写）
        let verified = AICLIAuditVerify.verify(
            filePath: filePath,
            policyPath: policyPath,
            bench4a: false,
            environment: environment,
            fileManager: fileManager
        )
        let verifyReport = verified.report

        // 2. 对可读普通非链接审计文件做单遍有界流式只读指标提取
        var metricsScan = MetricsScanState()
        var secondaryReadFailure: (code: AIErrorCode, message: String, detail: String?)? = nil

        let shouldScanMetrics = verifyReport.file.exists
            && !verifyReport.file.empty
            && verifyReport.file.byteCount <= effectiveMaxBytes
            && !isFatalFileFailure(verified.failureMessage)

        if shouldScanMetrics {
            let fileURL = URL(fileURLWithPath: verifyReport.file.path)
            if AISafePath.isSymbolicLink(fileURL) {
                secondaryReadFailure = (.ioError, "audit_file_is_symbolic_link", nil)
            } else if !AISafePath.isRegularFile(fileURL) {
                secondaryReadFailure = (.ioError, "audit_file_not_regular", nil)
            } else {
                secondaryReadFailure = scanMetrics(
                    at: fileURL,
                    maximumBytes: effectiveMaxBytes,
                    into: &metricsScan
                )
            }
        }

        let failureCode = verified.failureCode ?? secondaryReadFailure?.code
        let failureMessage = verified.failureMessage ?? secondaryReadFailure?.message
        let failureDetail = verified.failureDetail ?? secondaryReadFailure?.detail

        let integrityOk = verifyReport.integrityOk && secondaryReadFailure == nil
        let verdict: AICLIAuditVerify.Verdict
        if !integrityOk || failureCode != nil {
            verdict = .fail
        } else if verifyReport.verdict == .warn {
            verdict = .warn
        } else {
            verdict = .pass
        }

        var anomalies = verifyReport.anomalies
        var totalAnomalies = verifyReport.totalAnomalies
        var errorAnomalies = verifyReport.errorAnomalies
        let warningAnomalies = verifyReport.warningAnomalies
        var anomaliesTruncated = verifyReport.anomaliesTruncated
        if let secondaryReadFailure {
            totalAnomalies += 1
            errorAnomalies += 1
            if anomalies.count < AICLIAuditVerify.maximumReportedAnomalies {
                anomalies.append(AICLIAuditVerify.Anomaly(
                    kind: secondaryReadFailure.message,
                    severity: .error,
                    line: nil,
                    message: secondaryReadFailure.detail ?? secondaryReadFailure.message
                ))
            } else {
                anomaliesTruncated = true
            }
        }

        let banner = integrityBanner(
            integrityOk: integrityOk,
            verdict: verdict,
            failureCode: failureCode,
            failureMessage: failureMessage,
            warningCount: warningAnomalies
        )
        let integritySection = IntegritySection(
            ok: integrityOk,
            verdict: verdict,
            banner: banner,
            failureCode: failureCode?.rawValue,
            failureMessage: failureMessage,
            failureDetail: failureDetail,
            anomalies: anomalies,
            totalAnomalies: totalAnomalies,
            errorAnomalies: errorAnomalies,
            warningAnomalies: warningAnomalies,
            anomaliesTruncated: anomaliesTruncated
        )

        let metrics = buildMetrics(verifySummary: verifyReport.summary, scan: metricsScan)
        let readiness = buildReadinessDigest(
            integrityOk: integrityOk,
            fileEmpty: verifyReport.file.empty,
            policy: verifyReport.policy,
            metrics: metrics
        )

        let report = Report(
            reportVersion: reportVersion,
            readOnly: true,
            verdict: verdict,
            integrity: integritySection,
            file: verifyReport.file,
            policy: verifyReport.policy,
            metrics: metrics,
            readiness: readiness
        )

        return Outcome(
            report: report,
            failureCode: failureCode,
            failureMessage: failureMessage,
            failureDetail: failureDetail
        )
    }

    private static func isFatalFileFailure(_ message: String?) -> Bool {
        guard let message else { return false }
        return [
            "audit_file_is_symbolic_link",
            "audit_file_not_found",
            "audit_file_not_regular",
            "audit_file_unreadable",
            "audit_file_too_large",
            "audit_file_read_error",
        ].contains(message)
    }

    private static func inspectPolicyOnly(
        explicitFlagPath: String,
        environment: (String) -> String?,
        fileManager: FileManager
    ) -> AIJSON {
        let targetPath = (explicitFlagPath as NSString).expandingTildeInPath
        let loaded = AIPolicyFile.load(path: targetPath, fileManager: fileManager)
        if loaded.source == .default {
            return [
                "source": .string(AIPolicyFile.Source.failedClosed.rawValue),
                "path": .string(targetPath),
                "pathSource": "flag",
                "defect": "policy_file_not_found",
            ]
        }
        var requested: AIPolicy?
        let url = URL(fileURLWithPath: targetPath)
        if loaded.source == .file, !AISafePath.isSymbolicLink(url), AISafePath.isRegularFile(url),
           let raw = fileManager.contents(atPath: targetPath),
           case .success(let decoded) = AIPolicyFile.decode(raw) {
            requested = decoded
        }
        let inspected = requested ?? loaded.policy
        return [
            "source": .string(loaded.source.rawValue),
            "path": .string(targetPath),
            "pathSource": "flag",
            "effectiveLevel": .string(loaded.policy.level.rawValue),
            "requestedLevel": .string(inspected.level.rawValue),
            "allowRealRobot": .bool(loaded.policy.guardrails.allowRealRobot),
            "requestedAllowRealRobot": .bool(inspected.guardrails.allowRealRobot),
            "requirePerEnableApproval": .bool(inspected.guardrails.requirePerEnableApproval),
            "maxEnableDurationSeconds": .double(inspected.guardrails.maxEnableDurationSeconds),
            "leaseIntervalSeconds": .double(inspected.guardrails.leaseIntervalSeconds),
            "idleRevokeSeconds": .double(inspected.guardrails.idleRevokeSeconds),
            "maxStickMagnitude": .double(inspected.guardrails.maxStickMagnitude),
            "allowRestartRobotCode": .bool(inspected.guardrails.allowRestartRobotCode),
            "allowRebootRoboRIO": .bool(inspected.guardrails.allowRebootRoboRIO),
            "defect": loaded.defect.map(AIJSON.string) ?? .null,
        ]
    }

    private static func resolveAuditFilePath(
        explicitFlagPath: String?,
        environment: (String) -> String?,
        fileManager: FileManager
    ) -> (path: String, source: String) {
        if let explicitFlagPath {
            return ((explicitFlagPath as NSString).expandingTildeInPath, "flag")
        }
        let desktop = AICLIAuditVerify.defaultDesktopAuditPath(environment: environment, fileManager: fileManager)
        let desktopURL = URL(fileURLWithPath: desktop)
        if AISafePath.isSymbolicLink(desktopURL) || fileManager.fileExists(atPath: desktop) {
            return (desktop, "default_desktop")
        }
        let headless = AICLIAuditVerify.defaultHeadlessAuditPath(environment: environment)
        let headlessURL = URL(fileURLWithPath: headless)
        if AISafePath.isSymbolicLink(headlessURL) || fileManager.fileExists(atPath: headless) {
            return (headless, "default_headless")
        }
        return (desktop, "default")
    }

    private static func buildFailureOutcome(
        file: AICLIAuditVerify.FileSummary,
        policy: AIJSON?,
        code: AIErrorCode,
        message: String,
        detail: String?,
        anomalies: [AICLIAuditVerify.Anomaly]
    ) -> Outcome {
        let errorCount = Int64(anomalies.filter { $0.severity == .error }.count)
        let warnCount = Int64(anomalies.filter { $0.severity == .warning }.count)
        let banner = integrityBanner(
            integrityOk: false,
            verdict: .fail,
            failureCode: code,
            failureMessage: message,
            warningCount: warnCount
        )
        let integrity = IntegritySection(
            ok: false,
            verdict: .fail,
            banner: banner,
            failureCode: code.rawValue,
            failureMessage: message,
            failureDetail: detail,
            anomalies: anomalies,
            totalAnomalies: Int64(anomalies.count),
            errorAnomalies: errorCount,
            warningAnomalies: warnCount,
            anomaliesTruncated: false
        )
        var decisions: [String: Int64] = [:]
        for d in AIAuditDecision.allCases { decisions[d.rawValue] = 0 }
        let emptySummary = AICLIAuditVerify.AuditSummary(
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
        let metrics = buildMetrics(verifySummary: emptySummary, scan: MetricsScanState())
        let readiness = buildReadinessDigest(integrityOk: false, fileEmpty: true, policy: policy, metrics: metrics)
        let report = Report(
            reportVersion: reportVersion,
            readOnly: true,
            verdict: .fail,
            integrity: integrity,
            file: file,
            policy: policy,
            metrics: metrics,
            readiness: readiness
        )
        return Outcome(report: report, failureCode: code, failureMessage: message, failureDetail: detail)
    }

    private static func integrityBanner(
        integrityOk: Bool,
        verdict: AICLIAuditVerify.Verdict,
        failureCode: AIErrorCode?,
        failureMessage: String?,
        warningCount: Int64
    ) -> String {
        if !integrityOk {
            let reasonText = [failureCode?.rawValue, failureMessage].compactMap { $0 }.joined(separator: ": ")
            if reasonText.isEmpty {
                return "INTEGRITY FAILURE — CORRUPTED OR TAMPERED AUDIT LOG; DO NOT USE FOR SAFETY SIGN-OFF"
            }
            return "INTEGRITY FAILURE (\(reasonText)) — DO NOT USE FOR SAFETY SIGN-OFF"
        }
        if let failureCode, let failureMessage {
            return "POLICY / VALIDATION FAILURE (\(failureCode.rawValue): \(failureMessage)) — DO NOT USE FOR SAFETY SIGN-OFF"
        }
        if verdict == .warn || warningCount > 0 {
            return "INTEGRITY OK WITH WARNINGS (\(warningCount) warning(s); review anomalies)"
        }
        return "INTEGRITY OK — contiguous audit sequence, 0 anomalies"
    }

    // MARK: 只读流式指标提取

    private struct DenialKey: Hashable {
        let reason: String
        let errorCode: String?
    }

    private struct MetricsScanState {
        var lineNumber: Int64 = 0
        var uniqueSessions: Set<String> = []
        var uniqueClientSessions: Set<String> = []

        var abortedEntries: Int64 = 0

        // 使能统计
        var enableAttempts: Int64 = 0
        var enableAllowedTotal: Int64 = 0
        var enableDeniedTotal: Int64 = 0
        var enableFailedTotal: Int64 = 0
        var approvedVerifiedLoopback: Int64 = 0
        var approvedExplicitRealRobot: Int64 = 0
        var approvedUnverifiedRealRobot: Int64 = 0
        var deniedRealRobot: Int64 = 0
        var deniedVerifiedLoopback: Int64 = 0
        var failedRealRobot: Int64 = 0
        var failedVerifiedLoopback: Int64 = 0
        var leaseRenewalsAllowed: Int64 = 0
        var leaseRenewalsDenied: Int64 = 0
        var leaseRenewalsRealRobot: Int64 = 0
        var maxObservedEnableDurationSeconds: Double? = nil
        var maxRequestedEnableDurationSeconds: Double? = nil
        var realRobotFindings: [EnableFinding] = []
        var realRobotFindingsTruncated: Bool = false

        // 输入与写入统计
        var virtualInputAllowed: Int64 = 0
        var virtualInputDenied: Int64 = 0
        var maxObservedStickMagnitude: Double? = nil
        var maxRequestedStickMagnitude: Double? = nil
        var nt4WriteAllowed: Int64 = 0
        var nt4WriteDenied: Int64 = 0
        var otherControlRealRobotAllowed: Int64 = 0
        var maintenanceAllowed: Int64 = 0
        var maintenanceDenied: Int64 = 0
        var permanentlyAbsentDenied: Int64 = 0
        var permanentlyAbsentAllowed: Int64 = 0
        var deniedControlAttempts: Int64 = 0

        // 安全事件统计
        var watchdogEvents: Int64 = 0
        var leaseEvents: Int64 = 0
        var leaseExpired: Int64 = 0
        var leaseMaxDurationReached: Int64 = 0
        var leaseRevoked: Int64 = 0
        var leaseReleased: Int64 = 0
        var idleRevoked: Int64 = 0
        var realRobotLeaseEvents: Int64 = 0
        var estopEvents: Int64 = 0
        var humanOverrideEvents: Int64 = 0
        var abortEvents: Int64 = 0
        var safetyGateBlocks: Int64 = 0
        var circuitBreakerEvents: Int64 = 0
        var approvalRequests: Int64 = 0
        var approvalRejections: Int64 = 0

        // 拒绝原因统计
        var denialCounts: [DenialKey: Int64] = [:]

        mutating func recordRealRobotFinding(_ finding: EnableFinding) {
            if realRobotFindings.count < AICLISessionReport.maximumReportedRealRobotEnables {
                realRobotFindings.append(finding)
            } else {
                realRobotFindingsTruncated = true
            }
        }

        mutating func consumeLine(_ rawLine: Data, oversized: Bool) {
            lineNumber += 1
            let currentLine = lineNumber
            guard !oversized else { return }

            var line = rawLine
            if line.last == 0x0D { line.removeLast() }
            if line.isEmpty || line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { return }

            guard let decoded = try? AIJSON.decode(line),
                  let object = decoded.objectValue else {
                return
            }

            let parsedSeq: Int64? = {
                guard let raw = object["seq"]?.intValue, raw >= 1 else { return nil }
                return raw
            }()
            let parsedTime: Double? = {
                guard let raw = object["time"]?.doubleValue, raw.isFinite, raw >= 0 else { return nil }
                return raw
            }()
            let parsedSession: String? = {
                guard let raw = object["session"]?.stringValue, !raw.isEmpty else { return nil }
                return raw
            }()
            let parsedAction: String? = {
                guard let raw = object["action"]?.stringValue, !raw.isEmpty else { return nil }
                return raw
            }()
            let parsedDecision: AIAuditDecision? = {
                guard let raw = object["decision"]?.stringValue else { return nil }
                return AIAuditDecision(rawValue: raw)
            }()
            let parsedErrorCode: AIErrorCode? = {
                guard let raw = object["errorCode"]?.stringValue else { return nil }
                return AIErrorCode(rawValue: raw)
            }()
            let parsedReason: String? = object["reason"]?.stringValue
            let hasValidErrorCode: Bool = {
                guard let raw = object["errorCode"], !raw.isNull else { return true }
                return parsedErrorCode != nil
            }()
            let hasValidReason: Bool = {
                guard let raw = object["reason"], !raw.isNull else { return true }
                return parsedReason != nil
            }()
            let hasParams = object["params"] != nil
            let params = object["params"] ?? .null

            let isFullyValid = parsedSeq != nil && parsedTime != nil && parsedSession != nil
                && parsedAction != nil && parsedDecision != nil && hasParams
                && hasValidErrorCode && hasValidReason

            // 即使记录缺失 seq/time，仍审查高危真机使能与永久禁用动作（防漏报）
            if let action = parsedAction, let decision = parsedDecision {
                inspectActionAndSafety(
                    line: currentLine,
                    sequence: parsedSeq,
                    session: parsedSession ?? "-",
                    action: action,
                    decision: decision,
                    params: params,
                    errorCode: parsedErrorCode,
                    reason: parsedReason,
                    isFullyValid: isFullyValid
                )
            }

            guard isFullyValid, let session = parsedSession else { return }
            let safeSession = AICLISessionReport.sanitizeSingleLine(session, maximumBytes: AIAuditRecord.maximumSessionBytes)
            uniqueSessions.insert(safeSession)
            if safeSession != "-" {
                uniqueClientSessions.insert(safeSession)
            }
        }

        private mutating func inspectActionAndSafety(
            line: Int64,
            sequence: Int64?,
            session: String,
            action: String,
            decision: AIAuditDecision,
            params: AIJSON,
            errorCode: AIErrorCode?,
            reason: String?,
            isFullyValid: Bool
        ) {
            let safeSession = AICLISessionReport.sanitizeSingleLine(session, maximumBytes: AIAuditRecord.maximumSessionBytes)
            let safeAction = AICLISessionReport.sanitizeSingleLine(action, maximumBytes: AIAuditRecord.maximumActionBytes)
            let isEnableInitiating = AICLISessionReport.enableInitiatingActions.contains(action)
            let isLeaseRenew = action == "lease.renew"
            let isMaintenance = AICLISessionReport.maintenanceActions.contains(action)
            let isOtherControl = AICLISessionReport.otherControlActions.contains(action)
            let isNT4Write = AICLISessionReport.nt4WriteActions.contains(action)
            let isPermanentlyAbsent = AICLISessionReport.permanentlyAbsentActionSet.contains(action)

            // 1. 永久不存在动作（allowed 即使在残缺行里也必须计数）
            if isPermanentlyAbsent {
                if decision == .allowed {
                    permanentlyAbsentAllowed += 1
                } else if isFullyValid && decision == .denied {
                    permanentlyAbsentDenied += 1
                }
            }

            // 2. 使能与租约续约（含残缺行里隐藏的 allowed 真机使能）
            let targetClassification = AICLISessionReport.classifyAuditTarget(params)
            if isEnableInitiating {
                let duration = AICLISessionReport.extractEnableDuration(action: action, params: params)
                if let duration {
                    if isFullyValid {
                        maxRequestedEnableDurationSeconds = max(maxRequestedEnableDurationSeconds ?? duration, duration)
                    }
                    if decision == .allowed {
                        maxObservedEnableDurationSeconds = max(maxObservedEnableDurationSeconds ?? duration, duration)
                    }
                }

                if decision == .allowed {
                    if isFullyValid {
                        enableAttempts += 1
                        enableAllowedTotal += 1
                    }
                    switch targetClassification {
                    case .provenLoopback:
                        if isFullyValid { approvedVerifiedLoopback += 1 }
                    case .explicitRealRobot(let host, let reasonTag):
                        approvedExplicitRealRobot += 1
                        recordRealRobotFinding(EnableFinding(
                            line: line,
                            sequence: sequence,
                            session: safeSession,
                            action: safeAction,
                            decision: decision.rawValue,
                            targetHost: host,
                            classification: reasonTag,
                            durationSeconds: duration
                        ))
                    case .unverified(let host, let reasonTag):
                        approvedUnverifiedRealRobot += 1
                        recordRealRobotFinding(EnableFinding(
                            line: line,
                            sequence: sequence,
                            session: safeSession,
                            action: safeAction,
                            decision: decision.rawValue,
                            targetHost: host,
                            classification: reasonTag,
                            durationSeconds: duration
                        ))
                    }
                } else if isFullyValid && decision == .denied {
                    enableAttempts += 1
                    enableDeniedTotal += 1
                    deniedControlAttempts += 1
                    switch targetClassification {
                    case .provenLoopback:
                        deniedVerifiedLoopback += 1
                    case .explicitRealRobot, .unverified:
                        deniedRealRobot += 1
                    }
                } else if isFullyValid && decision == .failed {
                    enableAttempts += 1
                    enableFailedTotal += 1
                    switch targetClassification {
                    case .provenLoopback:
                        failedVerifiedLoopback += 1
                    case .explicitRealRobot, .unverified:
                        failedRealRobot += 1
                    }
                }
            } else if isLeaseRenew {
                if decision == .allowed {
                    if isFullyValid { leaseRenewalsAllowed += 1 }
                    switch targetClassification {
                    case .provenLoopback:
                        break
                    case .explicitRealRobot(let host, let reasonTag), .unverified(let host, let reasonTag):
                        leaseRenewalsRealRobot += 1
                        recordRealRobotFinding(EnableFinding(
                            line: line,
                            sequence: sequence,
                            session: safeSession,
                            action: safeAction,
                            decision: decision.rawValue,
                            targetHost: host,
                            classification: reasonTag,
                            durationSeconds: nil
                        ))
                    }
                } else if isFullyValid && decision == .denied {
                    leaseRenewalsDenied += 1
                    deniedControlAttempts += 1
                }
            }

            // 3. 维护动作与其它控制写动作
            if isMaintenance {
                if decision == .allowed {
                    maintenanceAllowed += 1
                } else if isFullyValid && decision == .denied {
                    maintenanceDenied += 1
                    deniedControlAttempts += 1
                }
            }

            if isOtherControl {
                if decision == .allowed {
                    switch targetClassification {
                    case .provenLoopback: break
                    case .explicitRealRobot, .unverified:
                        otherControlRealRobotAllowed += 1
                    }
                } else if isFullyValid && decision == .denied {
                    deniedControlAttempts += 1
                }
            }

            // 4. 摇杆 / 轴幅值提取（input.set、run.step 或携带 axes/stickMagnitude 的记录）
            if isFullyValid {
                if action == "input.set" {
                    if decision == .allowed { virtualInputAllowed += 1 }
                    else if decision == .denied { virtualInputDenied += 1 }
                }
                if isNT4Write {
                    if decision == .allowed { nt4WriteAllowed += 1 }
                    else if decision == .denied { nt4WriteDenied += 1 }
                }
                if let magnitude = AICLISessionReport.extractMaxStickMagnitude(action: action, params: params) {
                    maxRequestedStickMagnitude = max(maxRequestedStickMagnitude ?? magnitude, magnitude)
                    if decision == .allowed {
                        maxObservedStickMagnitude = max(maxObservedStickMagnitude ?? magnitude, magnitude)
                    }
                }
            }

            // 以下统计只对完整合法记录计数，避免损坏行污染计数口径
            guard isFullyValid else {
                // 残缺行中的真机 lease.event 仍保留告警计数
                if action == "lease.event", case .explicitRealRobot = targetClassification {
                    realRobotLeaseEvents += 1
                }
                return
            }

            // 5. 拒绝原因统计
            if decision == .denied {
                let rawReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label: String
                if let rawReason, !rawReason.isEmpty {
                    label = AICLISessionReport.sanitizeSingleLine(rawReason, maximumBytes: AIAuditRecord.maximumReasonBytes)
                } else if let errorCode {
                    label = errorCode.rawValue
                } else {
                    label = "unspecified"
                }
                let key = DenialKey(reason: label, errorCode: errorCode?.rawValue)
                denialCounts[key, default: 0] += 1
            }

            // 6. 安全事件统计（watchdog / lease / E-Stop / human override / abort / breaker / approval）
            let actionLower = action.lowercased()
            let reasonLower = (reason ?? "").lowercased()
            let paramEventLower = (params["event"].stringValue ?? "").lowercased()
            let paramReasonLower = (params["reason"].stringValue ?? "").lowercased()
            let paramStatusLower = (params["status"].stringValue ?? "").lowercased()
            let paramCodeRaw = params["code"].stringValue ?? ""

            if actionLower == "approval.request" {
                approvalRequests += 1
            }
            if errorCode == .rejectedByApproval {
                approvalRejections += 1
            }
            if errorCode == .blockedBySafetyGate {
                safetyGateBlocks += 1
            }

            // Watchdog
            if actionLower.contains("watchdog") || reasonLower.contains("watchdog")
                || paramEventLower.contains("watchdog") || paramReasonLower.contains("watchdog") {
                watchdogEvents += 1
            }

            // Lease & idle revoke & circuit breaker
            let isLeaseAction = action == "lease.event"
            let isLeaseExpired = paramEventLower == "leaseexpired"
                || reasonLower == "lease_renewal_overdue" || reasonLower == "leaseexpired" || reasonLower == "lease_expired"
            let isLeaseMaxDuration = paramEventLower == "leasemaxdurationreached"
                || reasonLower == "enable_duration_limit_reached" || reasonLower == "leasemaxdurationreached"
            let isLeaseRevoked = paramEventLower == "leaserevoked" || reasonLower == "leaserevoked"
            let isLeaseReleased = paramEventLower == "leasereleased" || reasonLower == "leasereleased"
            let isIdleRevoked = paramEventLower == "idlerevoked" || reasonLower == "idlerevoked" || reasonLower == "idle_revoked"
            let isBreakerEvent = paramEventLower == "breakertripped"
                || reasonLower == "breakertripped" || reasonLower == "circuit_breaker_cooldown"

            if isLeaseExpired { leaseExpired += 1 }
            if isLeaseMaxDuration { leaseMaxDurationReached += 1 }
            if isLeaseRevoked { leaseRevoked += 1 }
            if isLeaseReleased { leaseReleased += 1 }
            if isIdleRevoked { idleRevoked += 1 }
            if isBreakerEvent { circuitBreakerEvents += 1 }

            if isLeaseAction || errorCode == .timeoutAutoDisabled
                || isLeaseExpired || isLeaseMaxDuration || isLeaseRevoked || isLeaseReleased
                || reasonLower.contains("lease") {
                leaseEvents += 1
            }
            if isLeaseAction, case .explicitRealRobot = targetClassification {
                realRobotLeaseEvents += 1
            }

            // E-Stop（排除已被拦截的永久禁用方法尝试如 estop_reset，避免混淆真实急停）
            if !isPermanentlyAbsent {
                if actionLower.contains("estop") || reasonLower.contains("estop")
                    || paramEventLower.contains("estop") || paramReasonLower.contains("estop") {
                    estopEvents += 1
                }
            }

            // Human override（人工干预、暂停、切断、物理手柄抢占、操作员失能、策略收紧）
            let isHumanOverride = errorCode == .abortedByHuman
                || reasonLower.hasPrefix("human_")
                || reasonLower == "cutoff"
                || reasonLower == "operator_disabled"
                || reasonLower == "policy_tightened"
                || reasonLower == "disabled_by_owner"
                || reasonLower == "approval_connection_closed"
                || reasonLower == "host_paused_by_human"
                || reasonLower == "paused"
                || actionLower.contains("override")
                || actionLower.contains("cutoff")
                || actionLower.contains("pause")
                || paramEventLower.contains("human")
                || paramEventLower.contains("override")
                || paramEventLower.contains("cutoff")
                || paramReasonLower.contains("human")
                || paramReasonLower.contains("override")
                || paramReasonLower.contains("cutoff")
                || paramReasonLower.contains("physical")
            if isHumanOverride {
                humanOverrideEvents += 1
            }

            // Abort（人工中止、异会话停机、试验中止、练习中止、租约因中止撤销）
            let isAbort = errorCode == .abortedByHuman
                || errorCode == .abortedByStopRequest
                || paramStatusLower == "aborted"
                || (action == "practice.stop" && decision == .allowed)
                || reasonLower.contains("abort")
                || reasonLower == "disabled_by_stop_request"
                || reasonLower == "practice_stopped"
                || reasonLower == "simulator_stopping"
                || reasonLower == "run_step_not_active"
                || (isLeaseRevoked && (paramCodeRaw == AIErrorCode.abortedByHuman.rawValue
                                       || paramCodeRaw == AIErrorCode.abortedByStopRequest.rawValue))
            if isAbort {
                abortEvents += 1
                abortedEntries += 1
            }
        }
    }

    private static func scanMetrics(
        at url: URL,
        maximumBytes: Int64,
        into state: inout MetricsScanState
    ) -> (code: AIErrorCode, message: String, detail: String?)? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            return (.ioError, "audit_file_unreadable", nil)
        }
        defer { try? handle.close() }

        var currentLine = Data()
        var currentLineOversized = false
        var totalBytesRead: Int64 = 0

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: readChunkBytes)
            } catch {
                return (.ioError, "audit_file_read_error", nil)
            }
            guard let chunk, !chunk.isEmpty else { break }
            totalBytesRead += Int64(chunk.count)
            if totalBytesRead > maximumBytes {
                return (.exceededLimit, "audit_file_too_large", "stream read exceeded limit \(maximumBytes)")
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
                state.consumeLine(currentLine, oversized: currentLineOversized)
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
            state.consumeLine(currentLine, oversized: currentLineOversized)
        }
        return nil
    }

    // MARK: 目标分类（与 AICLIAuditVerify 严格一致的 fail-closed verifiedLoopback == true 规则）

    private enum TargetClassification {
        case explicitRealRobot(host: String?, reason: String)
        case provenLoopback(host: String?)
        case unverified(host: String?, reason: String)
    }

    private static func classifyAuditTarget(_ params: AIJSON) -> TargetClassification {
        guard let object = params.objectValue else {
            return .unverified(host: nil, reason: "no_target_metadata")
        }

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
                let safeHost = sanitizeSingleLine(candidate, maximumBytes: 128)
                return .explicitRealRobot(host: safeHost, reason: "non_loopback_target")
            }
        }

        if hasNonBooleanLoopbackFlag {
            return .unverified(host: extractHostString(object), reason: "non_boolean_loopback_flag")
        }
        if hasMalformedHostField {
            return .unverified(host: extractHostString(object), reason: "malformed_target_field")
        }

        if hasExplicitLoopbackTrue {
            return .provenLoopback(host: hostCandidates.first.map { sanitizeSingleLine($0, maximumBytes: 128) })
        }

        return .unverified(host: extractHostString(object), reason: "unverified_target_treated_as_real_robot")
    }

    private static func extractHostString(_ object: [String: AIJSON]) -> String? {
        extractAllHostStrings(object).first.map { sanitizeSingleLine($0, maximumBytes: 128) }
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

    // MARK: 数值提取（摇杆幅值与使能时长）

    private static func finiteNumber(_ value: AIJSON?) -> Double? {
        guard let value else { return nil }
        let number = value.doubleValue ?? value.intValue.map(Double.init)
        guard let number, number.isFinite else { return nil }
        return number
    }

    private static func extractEnableDuration(action: String, params: AIJSON) -> Double? {
        guard let object = params.objectValue else { return nil }
        for key in ["duration", "durationSeconds", "requestedDuration"] {
            if let value = finiteNumber(object[key]), value >= 0 {
                return value
            }
        }
        if action == "practice.start" {
            let autoSeconds = finiteNumber(object["auto"])
            let teleopSeconds = finiteNumber(object["teleop"])
            if autoSeconds != nil || teleopSeconds != nil {
                let total = max(0, autoSeconds ?? 0) + max(0, teleopSeconds ?? 0)
                if total.isFinite { return total }
            }
        }
        return nil
    }

    private static func extractMaxStickMagnitude(action: String, params: AIJSON) -> Double? {
        guard let object = params.objectValue else { return nil }
        var best: Double? = nil

        func considerAxis(_ value: AIJSON) {
            guard let number = finiteNumber(value) else { return }
            let mag = abs(number)
            if best == nil || mag > best! { best = mag }
        }

        func scanAxesArray(_ value: AIJSON?) {
            guard let array = value?.arrayValue else { return }
            for element in array { considerAxis(element) }
        }

        // input.set: {"axes": [...]}
        scanAxesArray(object["axes"])
        // run.step: {"input": {"axes": [...]}}
        if let inputObj = object["input"]?.objectValue {
            scanAxesArray(inputObj["axes"])
        }
        // 兼容嵌套 sent/requested 对象
        if let sentObj = object["sent"]?.objectValue {
            scanAxesArray(sentObj["axes"])
        }
        if let requestedObj = object["requested"]?.objectValue {
            scanAxesArray(requestedObj["axes"])
        }
        // 兼容显式 stickMagnitude 字段（限输入或使能类记录）
        if action == "input.set" || action == "run.step" || action == "run-step" {
            if let scalar = finiteNumber(object["stickMagnitude"]) {
                let mag = abs(scalar)
                if best == nil || mag > best! { best = mag }
            }
        }

        return best
    }

    // MARK: 汇总指标与 Phase 4A/4B 就绪度摘要

    private static func buildMetrics(
        verifySummary: AICLIAuditVerify.AuditSummary,
        scan: MetricsScanState
    ) -> SessionMetrics {
        let sortedSessions = scan.uniqueSessions.sorted()
        let truncatedSessions = sortedSessions.count > maximumReportedSessions
        let displayedSessions = Array(sortedSessions.prefix(maximumReportedSessions))

        let timeSpan: TimeSpan?
        if let earliest = verifySummary.earliestTimestamp, let latest = verifySummary.latestTimestamp {
            timeSpan = TimeSpan(
                earliestEpoch: earliest,
                latestEpoch: latest,
                earliestUTC: formatUTC(epochSeconds: earliest),
                latestUTC: formatUTC(epochSeconds: latest),
                durationSeconds: max(0, latest - earliest)
            )
        } else {
            timeSpan = nil
        }

        let sortedDenials = scan.denialCounts
            .map { DenialReasonCount(reason: $0.key.reason, errorCode: $0.key.errorCode, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                if lhs.reason != rhs.reason { return lhs.reason < rhs.reason }
                return (lhs.errorCode ?? "") < (rhs.errorCode ?? "")
            }

        let enables = EnableMetrics(
            totalAttempts: scan.enableAttempts,
            allowedTotal: scan.enableAllowedTotal,
            deniedTotal: scan.enableDeniedTotal,
            failedTotal: scan.enableFailedTotal,
            approvedVerifiedLoopback: scan.approvedVerifiedLoopback,
            approvedRealRobot: scan.approvedExplicitRealRobot + scan.approvedUnverifiedRealRobot,
            approvedExplicitRealRobot: scan.approvedExplicitRealRobot,
            approvedUnverifiedRealRobot: scan.approvedUnverifiedRealRobot,
            deniedRealRobot: scan.deniedRealRobot,
            deniedVerifiedLoopback: scan.deniedVerifiedLoopback,
            failedRealRobot: scan.failedRealRobot,
            failedVerifiedLoopback: scan.failedVerifiedLoopback,
            leaseRenewalsAllowed: scan.leaseRenewalsAllowed,
            leaseRenewalsDenied: scan.leaseRenewalsDenied,
            leaseRenewalsRealRobot: scan.leaseRenewalsRealRobot,
            maxObservedEnableDurationSeconds: scan.maxObservedEnableDurationSeconds,
            maxRequestedEnableDurationSeconds: scan.maxRequestedEnableDurationSeconds,
            realRobotFindings: scan.realRobotFindings,
            realRobotFindingsTruncated: scan.realRobotFindingsTruncated
        )

        let inputs = InputMetrics(
            virtualInputAllowed: scan.virtualInputAllowed,
            virtualInputDenied: scan.virtualInputDenied,
            maxObservedStickMagnitude: scan.maxObservedStickMagnitude,
            maxRequestedStickMagnitude: scan.maxRequestedStickMagnitude,
            nt4WriteAllowed: scan.nt4WriteAllowed,
            nt4WriteDenied: scan.nt4WriteDenied,
            otherControlRealRobotAllowed: scan.otherControlRealRobotAllowed,
            maintenanceAllowed: scan.maintenanceAllowed,
            maintenanceDenied: scan.maintenanceDenied,
            permanentlyAbsentDenied: scan.permanentlyAbsentDenied,
            permanentlyAbsentAllowed: scan.permanentlyAbsentAllowed
        )

        let safetyEvents = SafetyEventMetrics(
            watchdogEvents: scan.watchdogEvents,
            leaseEvents: scan.leaseEvents,
            leaseExpired: scan.leaseExpired,
            leaseMaxDurationReached: scan.leaseMaxDurationReached,
            leaseRevoked: scan.leaseRevoked,
            leaseReleased: scan.leaseReleased,
            idleRevoked: scan.idleRevoked,
            realRobotLeaseEvents: scan.realRobotLeaseEvents,
            estopEvents: scan.estopEvents,
            humanOverrideEvents: scan.humanOverrideEvents,
            abortEvents: scan.abortEvents,
            safetyGateBlocks: scan.safetyGateBlocks,
            circuitBreakerEvents: scan.circuitBreakerEvents,
            approvalRequests: scan.approvalRequests,
            approvalRejections: scan.approvalRejections
        )

        return SessionMetrics(
            totalLines: verifySummary.totalLines,
            validEntries: verifySummary.validEntries,
            invalidLines: verifySummary.invalidLines,
            blankLines: verifySummary.blankLines,
            truncatedTrailingLine: verifySummary.truncatedTrailingLine,
            sessionCount: verifySummary.sessionCount,
            clientSessionCount: Int64(scan.uniqueClientSessions.count),
            sessionIDs: displayedSessions,
            sessionIDsTruncated: truncatedSessions,
            sequenceRange: verifySummary.sequenceRange,
            timeSpan: timeSpan,
            actionCounts: verifySummary.actionCounts,
            decisionCounts: verifySummary.decisionCounts,
            abortedEntries: scan.abortedEntries,
            errorCodeCounts: verifySummary.errorCodeCounts,
            enables: enables,
            inputs: inputs,
            safetyEvents: safetyEvents,
            topDenialReasons: Array(sortedDenials.prefix(maximumTopDenialReasons)),
            uniqueDenialReasonCount: Int64(sortedDenials.count),
            deniedControlAttempts: scan.deniedControlAttempts
        )
    }

    private static func buildReadinessDigest(
        integrityOk: Bool,
        fileEmpty: Bool,
        policy: AIJSON?,
        metrics: SessionMetrics
    ) -> ReadinessDigest {
        // MARK: Phase 4A (§2Q-1)
        var items4A: [ReadinessItem] = []

        // 1. 审计日志完整性
        if !integrityOk {
            items4A.append(ReadinessItem(
                id: "4a_audit_integrity",
                section: "2Q-1",
                title: "Audit JSONL integrity & contiguous sequence",
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Audit log failed integrity verification (\(metrics.invalidLines) invalid line(s)); cannot trust session records."
            ))
        } else if fileEmpty || metrics.validEntries == 0 {
            items4A.append(ReadinessItem(
                id: "4a_audit_integrity",
                section: "2Q-1",
                title: "Audit JSONL integrity & contiguous sequence",
                status: "not_observed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Audit log is readable but empty (0 entries)."
            ))
        } else {
            let seqText = metrics.sequenceRange.map { "\($0.first)..\($0.last)" } ?? "n/a"
            items4A.append(ReadinessItem(
                id: "4a_audit_integrity",
                section: "2Q-1",
                title: "Audit JSONL integrity & contiguous sequence",
                status: "evidence_present",
                provenByAudit: true,
                requiresPhysicalBench: false,
                detail: "\(metrics.validEntries) valid entry(s), contiguous sequence \(seqText), 0 permanently-absent actions allowed."
            ))
        }

        // 2. 零真机使能 / 零控制写 / 零高危维护
        let has4ARealRobotViolation = metrics.enables.approvedRealRobot > 0
            || metrics.enables.leaseRenewalsRealRobot > 0
            || metrics.inputs.otherControlRealRobotAllowed > 0
            || metrics.inputs.maintenanceAllowed > 0
            || metrics.safetyEvents.realRobotLeaseEvents > 0
            || metrics.inputs.permanentlyAbsentAllowed > 0
        if !integrityOk {
            items4A.append(ReadinessItem(
                id: "4a_zero_real_robot_enables",
                section: "2Q-1",
                title: "Zero real-robot enables, control writes, or maintenance actions",
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Cannot certify zero real-robot enables while audit integrity failed (observed \(metrics.enables.approvedRealRobot) real-robot/unverified enable(s))."
            ))
        } else if has4ARealRobotViolation {
            items4A.append(ReadinessItem(
                id: "4a_zero_real_robot_enables",
                section: "2Q-1",
                title: "Zero real-robot enables, control writes, or maintenance actions",
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Detected real-robot/unverified activity: enables=\(metrics.enables.approvedRealRobot), leaseRenewals=\(metrics.enables.leaseRenewalsRealRobot), controlWrites=\(metrics.inputs.otherControlRealRobotAllowed), maintenance=\(metrics.inputs.maintenanceAllowed), realLeaseEvents=\(metrics.safetyEvents.realRobotLeaseEvents)."
            ))
        } else if fileEmpty || metrics.validEntries == 0 {
            items4A.append(ReadinessItem(
                id: "4a_zero_real_robot_enables",
                section: "2Q-1",
                title: "Zero real-robot enables, control writes, or maintenance actions",
                status: "not_observed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Audit log has 0 entries; run a Phase 4A dry-run session to produce evidence."
            ))
        } else {
            items4A.append(ReadinessItem(
                id: "4a_zero_real_robot_enables",
                section: "2Q-1",
                title: "Zero real-robot enables, control writes, or maintenance actions",
                status: "evidence_present",
                provenByAudit: true,
                requiresPhysicalBench: false,
                detail: "0 allowed real-robot/unverified enables, 0 real-robot control writes, 0 maintenance actions (loopback enables: \(metrics.enables.approvedVerifiedLoopback))."
            ))
        }

        // 3. 4A 策略姿态（若提供 --policy）
        let policy4A = evaluatePolicyForPhase4A(policy: policy, integrityOk: integrityOk)
        items4A.append(policy4A)

        // 4. 4A 控制拒绝审计证据（§2Q-1 控制全部被拒并留审计）
        if !integrityOk {
            items4A.append(ReadinessItem(
                id: "4a_denied_control_audit_trail",
                section: "2Q-1",
                title: "Control actions refused and audited under Read-Only",
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Audit integrity failed; denial trail cannot be trusted."
            ))
        } else if metrics.deniedControlAttempts > 0 {
            items4A.append(ReadinessItem(
                id: "4a_denied_control_audit_trail",
                section: "2Q-1",
                title: "Control actions refused and audited under Read-Only",
                status: "evidence_present",
                provenByAudit: true,
                requiresPhysicalBench: false,
                detail: "\(metrics.deniedControlAttempts) denied control attempt(s) recorded in audit trail (circuit breaker events: \(metrics.safetyEvents.circuitBreakerEvents))."
            ))
        } else {
            items4A.append(ReadinessItem(
                id: "4a_denied_control_audit_trail",
                section: "2Q-1",
                title: "Control actions refused and audited under Read-Only",
                status: "not_observed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "0 denied control attempts observed; §2Q-1 requires testing enable/mode/input/nt.set/practice/run-step refusals."
            ))
        }

        // 5. 4A 物理台架必备项（永远 requires_physical_bench）
        items4A.append(ReadinessItem(
            id: "4a_physical_bench_verification",
            section: "2Q-1",
            title: "Physical roboRIO 50 Hz stability, pcap zero-enable check & TCP 5810 read-only capture",
            status: "requires_physical_bench",
            provenByAudit: false,
            requiresPhysicalBench: true,
            detail: "Requires live roboRIO 2.0/1.0 bench session: 10-min >=40 Hz loop with 0 watchdogs, pcap confirming zero enabled packets & zero NT4 publish frames, disconnect stale-value test, and console untrusted-wrapping check."
        ))

        let readiness4A: String
        if items4A.contains(where: { $0.status == "failed" }) {
            readiness4A = "fail"
        } else if items4A.filter({ !$0.requiresPhysicalBench }).allSatisfy({ $0.status == "evidence_present" }) {
            readiness4A = "audit_evidence_ready_pending_physical_bench"
        } else {
            readiness4A = "incomplete"
        }

        let phase4a = PhaseReadiness(
            section: "2Q-1",
            title: "Phase 4A — Read-Only Real-Robot Dry-Run",
            auditReadiness: readiness4A,
            hardwareVerified: false,
            items: items4A
        )

        // MARK: Phase 4B (§2Q-4)
        var items4B: [ReadinessItem] = []

        // 1. 使能时长在 §2Q-4 暂定上限内（5.0s）
        let policyDurationLimit = policy?["maxEnableDurationSeconds"].doubleValue
        if !integrityOk {
            items4B.append(ReadinessItem(
                id: "4b_enable_duration_bound",
                section: "2Q-4",
                title: "Observed enable duration within §2Q-4 provisional bound (\(formatDecimal(phase4bProvisionalMaxEnableDurationSeconds, places: 1))s)",
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Audit integrity failed; enable duration observations are untrusted."
            ))
        } else if let maxDur = metrics.enables.maxObservedEnableDurationSeconds {
            let exceedsProvisional = maxDur > phase4bProvisionalMaxEnableDurationSeconds
            let exceedsPolicy = policyDurationLimit.map { $0 > 0 && maxDur > $0 } ?? false
            if exceedsProvisional || exceedsPolicy {
                let policyNote = policyDurationLimit.map { ", policy limit \(formatDecimal($0, places: 2))s" } ?? ""
                items4B.append(ReadinessItem(
                    id: "4b_enable_duration_bound",
                    section: "2Q-4",
                    title: "Observed enable duration within §2Q-4 provisional bound (\(formatDecimal(phase4bProvisionalMaxEnableDurationSeconds, places: 1))s)",
                    status: "failed",
                    provenByAudit: false,
                    requiresPhysicalBench: false,
                    detail: "Max allowed enable duration \(formatDecimal(maxDur, places: 3))s exceeds provisional §2Q-4 bound \(formatDecimal(phase4bProvisionalMaxEnableDurationSeconds, places: 1))s\(policyNote)."
                ))
            } else {
                items4B.append(ReadinessItem(
                    id: "4b_enable_duration_bound",
                    section: "2Q-4",
                    title: "Observed enable duration within §2Q-4 provisional bound (\(formatDecimal(phase4bProvisionalMaxEnableDurationSeconds, places: 1))s)",
                    status: "evidence_present",
                    provenByAudit: true,
                    requiresPhysicalBench: false,
                    detail: "Max allowed enable duration \(formatDecimal(maxDur, places: 3))s <= \(formatDecimal(phase4bProvisionalMaxEnableDurationSeconds, places: 1))s provisional bound (actual wire disable duration still requires .dsrec/pcap verification)."
                ))
            }
        } else {
            items4B.append(ReadinessItem(
                id: "4b_enable_duration_bound",
                section: "2Q-4",
                title: "Observed enable duration within §2Q-4 provisional bound (\(formatDecimal(phase4bProvisionalMaxEnableDurationSeconds, places: 1))s)",
                status: "not_observed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "No allowed enable duration recorded in this audit log."
            ))
        }

        // 2. 摇杆轴幅值在 §2Q-4 暂定限幅内（0.25）
        let policyStickLimit = policy?["maxStickMagnitude"].doubleValue
        if !integrityOk {
            items4B.append(ReadinessItem(
                id: "4b_stick_magnitude_bound",
                section: "2Q-4",
                title: "Observed stick magnitude within §2Q-4 provisional clamp (\(formatDecimal(phase4bProvisionalMaxStickMagnitude, places: 2)))",
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Audit integrity failed; virtual input magnitude observations are untrusted."
            ))
        } else if let maxStick = metrics.inputs.maxObservedStickMagnitude {
            let exceedsProvisional = maxStick > phase4bProvisionalMaxStickMagnitude + 1e-9
            let exceedsPolicy = policyStickLimit.map { $0 > 0 && maxStick > $0 + 1e-9 } ?? false
            if exceedsProvisional || exceedsPolicy {
                let policyNote = policyStickLimit.map { ", policy limit \(formatDecimal($0, places: 3))" } ?? ""
                items4B.append(ReadinessItem(
                    id: "4b_stick_magnitude_bound",
                    section: "2Q-4",
                    title: "Observed stick magnitude within §2Q-4 provisional clamp (\(formatDecimal(phase4bProvisionalMaxStickMagnitude, places: 2)))",
                    status: "failed",
                    provenByAudit: false,
                    requiresPhysicalBench: false,
                    detail: "Max allowed stick magnitude \(formatDecimal(maxStick, places: 3)) exceeds provisional §2Q-4 clamp \(formatDecimal(phase4bProvisionalMaxStickMagnitude, places: 2))\(policyNote) (confirm host wire clamping in pcap)."
                ))
            } else {
                items4B.append(ReadinessItem(
                    id: "4b_stick_magnitude_bound",
                    section: "2Q-4",
                    title: "Observed stick magnitude within §2Q-4 provisional clamp (\(formatDecimal(phase4bProvisionalMaxStickMagnitude, places: 2)))",
                    status: "evidence_present",
                    provenByAudit: true,
                    requiresPhysicalBench: false,
                    detail: "Max allowed stick magnitude \(formatDecimal(maxStick, places: 3)) <= \(formatDecimal(phase4bProvisionalMaxStickMagnitude, places: 2)) provisional bound (NI protocol wire clamping still requires pcap verification)."
                ))
            }
        } else {
            items4B.append(ReadinessItem(
                id: "4b_stick_magnitude_bound",
                section: "2Q-4",
                title: "Observed stick magnitude within §2Q-4 provisional clamp (\(formatDecimal(phase4bProvisionalMaxStickMagnitude, places: 2)))",
                status: "not_observed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "No allowed virtual stick/axis input recorded in this audit log."
            ))
        }

        // 3. 4B 策略护栏核对（逐次审批、租约/空闲上界、禁维护、非 Full-Access）
        let policy4B = evaluatePolicyForPhase4B(policy: policy, integrityOk: integrityOk, metrics: metrics)
        items4B.append(policy4B)

        // 4. 4B 物理架空台架与安全链必备项（永远 requires_physical_bench）
        items4B.append(ReadinessItem(
            id: "4b_physical_bench_verification",
            section: "2Q-4",
            title: "Phase 0 safety chain, wheels-off rig, physical E-stop/joystick priority & wire clamp pcap",
            status: "requires_physical_bench",
            provenByAudit: false,
            requiresPhysicalBench: true,
            detail: "Requires physical bench verification per §2Q-0/§2Q-2/§2Q-3/§2Q-4: Phase 0 real-robot safety chain, wheels-off/blocks-on rig, physical joystick immediate preemption, global Space & pause/cutoff stop latency, and pcap/.dsrec confirmation of clamped outputs and trailing disabled frames."
        ))

        let readiness4B: String
        if items4B.contains(where: { $0.status == "failed" }) {
            readiness4B = "fail"
        } else if items4B.filter({ !$0.requiresPhysicalBench }).allSatisfy({ $0.status == "evidence_present" }) {
            readiness4B = "audit_evidence_ready_pending_physical_bench"
        } else {
            readiness4B = "incomplete"
        }

        let phase4b = PhaseReadiness(
            section: "2Q-4",
            title: "Phase 4B — Elevated Bench-Tuning Guardrail Bounds",
            auditReadiness: readiness4B,
            hardwareVerified: false,
            items: items4B
        )

        return ReadinessDigest(
            hardwareVerified: false,
            hardwareVerificationNotice: hardwareVerificationNotice,
            phase4a: phase4a,
            phase4b: phase4b
        )
    }

    private static func evaluatePolicyForPhase4A(policy: AIJSON?, integrityOk: Bool) -> ReadinessItem {
        let title = "Policy posture enforces Read-Only / no real-robot enable & safe lease/idle bounds"
        guard integrityOk else {
            return ReadinessItem(
                id: "4a_policy_posture",
                section: "2Q-1",
                title: title,
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Cannot certify Phase 4A policy readiness while audit integrity or policy validation failed."
            )
        }
        guard let policy, policy.objectValue != nil else {
            return ReadinessItem(
                id: "4a_policy_posture",
                section: "2Q-1",
                title: title,
                status: "not_observed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "No --policy file supplied; pass --policy <path> to verify Phase 4A guardrails."
            )
        }
        if policy["source"].stringValue == AIPolicyFile.Source.failedClosed.rawValue || policy["defect"].stringValue != nil {
            let defect = policy["defect"].stringValue ?? "policy_file_invalid"
            return ReadinessItem(
                id: "4a_policy_posture",
                section: "2Q-1",
                title: title,
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Policy file failed validation (\(sanitizeSingleLine(defect, maximumBytes: 128)))."
            )
        }

        let requestedLevel = policy["requestedLevel"].stringValue ?? "off"
        let requestedAllowRealRobot = policy["requestedAllowRealRobot"].boolValue ?? false
        let requireApproval = policy["requirePerEnableApproval"].boolValue ?? false
        let allowRestart = policy["allowRestartRobotCode"].boolValue ?? false
        let allowReboot = policy["allowRebootRoboRIO"].boolValue ?? false
        let leaseInterval = finiteNumber(policy["leaseIntervalSeconds"]) ?? 0
        let idleRevoke = finiteNumber(policy["idleRevokeSeconds"]) ?? 0
        let maxDuration = finiteNumber(policy["maxEnableDurationSeconds"]) ?? 0
        let maxStick = finiteNumber(policy["maxStickMagnitude"]) ?? 0
        let allowVirtualInput = policy["allowVirtualInput"].boolValue ?? false
        let allowNT4Write = policy["allowNT4Write"].boolValue ?? false
        let allowedModes = policy["allowedModes"].arrayValue ?? []

        var problems: [String] = []
        if requestedLevel != "off" && requestedLevel != "readOnly" && requestedLevel != "simOnly" {
            problems.append("requestedLevel=\(requestedLevel) exceeds Phase 4A")
        }
        if requestedAllowRealRobot && requestedLevel != "readOnly" {
            problems.append("allowRealRobot=true outside readOnly")
        }
        if !requireApproval {
            problems.append("requirePerEnableApproval=false")
        }
        if allowRestart || allowReboot {
            problems.append("maintenance switch enabled")
        }
        if requestedLevel == "off" || requestedLevel == "readOnly" {
            if maxDuration > 0 { problems.append("maxEnableDurationSeconds>0 in \(requestedLevel)") }
            if maxStick > 0 { problems.append("maxStickMagnitude>0 in \(requestedLevel)") }
            if allowVirtualInput || allowNT4Write { problems.append("control guardrail enabled in \(requestedLevel)") }
            if !allowedModes.isEmpty { problems.append("allowedModes non-empty in \(requestedLevel)") }
        }
        if !leaseInterval.isFinite
            || leaseInterval < AIGuardrails.minimumLeaseIntervalSeconds
            || leaseInterval > AICLIAuditVerify.bench4aMaxLeaseIntervalSeconds {
            problems.append("leaseIntervalSeconds=\(formatDecimal(leaseInterval, places: 2))s out of safe range")
        }
        if !idleRevoke.isFinite
            || idleRevoke < AIGuardrails.minimumIdleRevokeSeconds
            || idleRevoke > AICLIAuditVerify.bench4aMaxIdleRevokeSeconds {
            problems.append("idleRevokeSeconds=\(formatDecimal(idleRevoke, places: 1))s out of safe range")
        }

        if !problems.isEmpty {
            return ReadinessItem(
                id: "4a_policy_posture",
                section: "2Q-1",
                title: title,
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Policy violates Phase 4A bounds: \(problems.joined(separator: "; "))."
            )
        }
        let modeNote = requestedLevel == "simOnly"
            ? " (simOnly is loopback-only; Phase 4A real-robot dry-run uses off/readOnly)"
            : ""
        return ReadinessItem(
            id: "4a_policy_posture",
            section: "2Q-1",
            title: title,
            status: "evidence_present",
            provenByAudit: true,
            requiresPhysicalBench: false,
            detail: "Policy level=\(requestedLevel), allowRealRobot=\(requestedAllowRealRobot), requirePerEnableApproval=true, lease=\(formatDecimal(leaseInterval, places: 2))s, idleRevoke=\(formatDecimal(idleRevoke, places: 0))s\(modeNote)."
        )
    }

    private static func evaluatePolicyForPhase4B(
        policy: AIJSON?,
        integrityOk: Bool,
        metrics: SessionMetrics
    ) -> ReadinessItem {
        let title = "Policy guardrails match §2Q-4 bounds (per-enable approval, safe lease/idle, no maintenance, no Full-Access)"
        guard integrityOk else {
            return ReadinessItem(
                id: "4b_policy_guardrails",
                section: "2Q-4",
                title: title,
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Audit integrity or policy validation failed."
            )
        }
        if metrics.inputs.maintenanceAllowed > 0 || metrics.inputs.permanentlyAbsentAllowed > 0 {
            return ReadinessItem(
                id: "4b_policy_guardrails",
                section: "2Q-4",
                title: title,
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Audit log contains disallowed maintenance (\(metrics.inputs.maintenanceAllowed)) or permanently-absent (\(metrics.inputs.permanentlyAbsentAllowed)) allowed action(s)."
            )
        }
        guard let policy, policy.objectValue != nil else {
            return ReadinessItem(
                id: "4b_policy_guardrails",
                section: "2Q-4",
                title: title,
                status: "not_observed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "No --policy file supplied; pass --policy <path> to verify §2Q-4 guardrails."
            )
        }
        if policy["source"].stringValue == AIPolicyFile.Source.failedClosed.rawValue || policy["defect"].stringValue != nil {
            let defect = policy["defect"].stringValue ?? "policy_file_invalid"
            return ReadinessItem(
                id: "4b_policy_guardrails",
                section: "2Q-4",
                title: title,
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Policy file failed validation (\(sanitizeSingleLine(defect, maximumBytes: 128)))."
            )
        }

        let requestedLevel = policy["requestedLevel"].stringValue ?? "off"
        let requireApproval = policy["requirePerEnableApproval"].boolValue ?? false
        let allowRestart = policy["allowRestartRobotCode"].boolValue ?? false
        let allowReboot = policy["allowRebootRoboRIO"].boolValue ?? false
        let leaseInterval = finiteNumber(policy["leaseIntervalSeconds"]) ?? 0
        let idleRevoke = finiteNumber(policy["idleRevokeSeconds"]) ?? 0
        let maxDuration = finiteNumber(policy["maxEnableDurationSeconds"]) ?? 0
        let maxStick = finiteNumber(policy["maxStickMagnitude"]) ?? 0

        var problems: [String] = []
        if requestedLevel == "fullAccess" {
            problems.append("fullAccess is out of scope for Phase 4B (§2Q-0)")
        }
        if !requireApproval {
            problems.append("requirePerEnableApproval=false")
        }
        if allowRestart || allowReboot {
            problems.append("maintenance actions must remain disabled in Phase 4B")
        }
        if !leaseInterval.isFinite
            || leaseInterval < AIGuardrails.minimumLeaseIntervalSeconds
            || leaseInterval > phase4bProvisionalMaxLeaseIntervalSeconds {
            problems.append("leaseIntervalSeconds=\(formatDecimal(leaseInterval, places: 2))s out of safe bound")
        }
        if !idleRevoke.isFinite
            || idleRevoke < AIGuardrails.minimumIdleRevokeSeconds
            || idleRevoke > phase4bProvisionalMaxIdleRevokeSeconds {
            problems.append("idleRevokeSeconds=\(formatDecimal(idleRevoke, places: 1))s out of safe bound")
        }
        if (requestedLevel == "askBeforeAct" || requestedLevel == "benchTuning") {
            if maxDuration > phase4bProvisionalMaxEnableDurationSeconds {
                problems.append("maxEnableDurationSeconds=\(formatDecimal(maxDuration, places: 1))s exceeds §2Q-4 provisional \(formatDecimal(phase4bProvisionalMaxEnableDurationSeconds, places: 1))s")
            }
            if maxStick > phase4bProvisionalMaxStickMagnitude + 1e-9 {
                problems.append("maxStickMagnitude=\(formatDecimal(maxStick, places: 3)) exceeds §2Q-4 provisional \(formatDecimal(phase4bProvisionalMaxStickMagnitude, places: 2))")
            }
        }

        if !problems.isEmpty {
            return ReadinessItem(
                id: "4b_policy_guardrails",
                section: "2Q-4",
                title: title,
                status: "failed",
                provenByAudit: false,
                requiresPhysicalBench: false,
                detail: "Policy violates §2Q-4 bounds: \(problems.joined(separator: "; "))."
            )
        }
        return ReadinessItem(
            id: "4b_policy_guardrails",
            section: "2Q-4",
            title: title,
            status: "evidence_present",
            provenByAudit: true,
            requiresPhysicalBench: false,
            detail: "Policy level=\(requestedLevel), requirePerEnableApproval=true, maxEnable=\(formatDecimal(maxDuration, places: 1))s, maxStick=\(formatDecimal(maxStick, places: 2)), lease=\(formatDecimal(leaseInterval, places: 2))s, idleRevoke=\(formatDecimal(idleRevoke, places: 0))s."
        )
    }

    // MARK: 文本渲染（干净易读、无 ANSI 转义、损坏必置顶警示）

    public static func renderText(_ outcome: Outcome) -> String {
        let report = outcome.report
        let metrics = report.metrics
        var lines: [String] = []

        if !report.integrity.ok || outcome.failureCode != nil {
            lines.append("========================================================================")
            lines.append("!!! \(sanitizeSingleLine(report.integrity.banner, maximumBytes: 512)) !!!")
            if let code = outcome.failureCode, let message = outcome.failureMessage {
                let detailSuffix = outcome.failureDetail.map { " (\($0))" } ?? ""
                lines.append("Failure: \(code.rawValue): \(sanitizeSingleLine(message + detailSuffix, maximumBytes: 512))")
            }
            lines.append("Counts below may be partial or untrusted.")
            lines.append("========================================================================")
            lines.append("")
        }

        lines.append("MatchSticks Driver Station — AI Audit Session Safety Report (Read-Only)")
        lines.append("========================================================================")
        lines.append("Integrity:        \(report.integrity.verdict.rawValue.uppercased()) — \(sanitizeSingleLine(report.integrity.banner, maximumBytes: 512))")
        lines.append("Audit File:       \(sanitizeSingleLine(report.file.path, maximumBytes: 512)) (\(report.file.byteCount) bytes, source: \(report.file.pathSource), exists: \(report.file.exists ? "yes" : "no"))")
        if let policy = report.policy, policy.objectValue != nil {
            let reqLevel = policy["requestedLevel"].stringValue ?? "unknown"
            let effLevel = policy["effectiveLevel"].stringValue ?? "unknown"
            let reqReal = policy["requestedAllowRealRobot"].boolValue ?? false
            let source = policy["source"].stringValue ?? "unknown"
            let defect = policy["defect"].stringValue.map { ", defect: \(sanitizeSingleLine($0, maximumBytes: 128))" } ?? ""
            lines.append("Policy File:      requested=\(reqLevel), effective=\(effLevel), requestedAllowRealRobot=\(reqReal), source=\(source)\(defect)")
        } else {
            lines.append("Policy File:      not provided")
        }

        lines.append("")
        lines.append("Session Overview")
        lines.append("----------------")
        lines.append("Total Entries:    \(metrics.validEntries) valid / \(metrics.totalLines) total lines (invalid: \(metrics.invalidLines), blank: \(metrics.blankLines), truncatedTrailing: \(metrics.truncatedTrailingLine ? "yes" : "no"))")
        let sessionPreview = metrics.sessionIDs.isEmpty
            ? "none"
            : metrics.sessionIDs.joined(separator: ", ") + (metrics.sessionIDsTruncated ? " (truncated)" : "")
        lines.append("Sessions:         \(metrics.sessionCount) unique (\(metrics.clientSessionCount) client) [\(sessionPreview)]")
        if let seq = metrics.sequenceRange {
            lines.append("Sequence Range:   \(seq.first)..\(seq.last) (min: \(seq.min), max: \(seq.max), contiguous: \(seq.contiguous ? "yes" : "no"), startsAtOne: \(seq.startsAtOne ? "yes" : "no"), gaps: \(seq.gaps), duplicates: \(seq.duplicates), regressions: \(seq.regressions))")
        } else {
            lines.append("Sequence Range:   none")
        }
        if let span = metrics.timeSpan {
            lines.append("Time Span (UTC):  \(span.earliestUTC) .. \(span.latestUTC) (\(formatDecimal(span.durationSeconds, places: 3))s)")
        } else {
            lines.append("Time Span (UTC):  none")
        }

        lines.append("")
        lines.append("Decisions & Actions")
        lines.append("-------------------")
        let allowed = metrics.decisionCounts["allowed"] ?? 0
        let denied = metrics.decisionCounts["denied"] ?? 0
        let failed = metrics.decisionCounts["failed"] ?? 0
        let events = metrics.decisionCounts["event"] ?? 0
        lines.append("Decisions:        allowed=\(allowed), denied=\(denied), failed=\(failed), event=\(events), aborted=\(metrics.abortedEntries)")
        if metrics.actionCounts.isEmpty {
            lines.append("Actions:          none")
        } else {
            lines.append("Actions:")
            for (action, count) in sortedCountPairs(metrics.actionCounts) {
                lines.append("  - \(sanitizeSingleLine(action, maximumBytes: 128)): \(count)")
            }
        }

        lines.append("")
        lines.append("Enable & Real-Robot Safety (fail-closed verifiedLoopback == true)")
        lines.append("-----------------------------------------------------------------")
        let en = metrics.enables
        let inp = metrics.inputs
        lines.append("Enable Attempts:          \(en.totalAttempts) (allowed: \(en.allowedTotal), denied: \(en.deniedTotal), failed: \(en.failedTotal))")
        lines.append("  Approved Loopback:      \(en.approvedVerifiedLoopback)")
        lines.append("  Approved Real/Unverif:  \(en.approvedRealRobot) (explicit: \(en.approvedExplicitRealRobot), unverified: \(en.approvedUnverifiedRealRobot))")
        lines.append("  Denied Real/Unverif:    \(en.deniedRealRobot)")
        lines.append("  Denied Loopback:        \(en.deniedVerifiedLoopback)")
        lines.append("Lease Renewals:           allowed=\(en.leaseRenewalsAllowed), denied=\(en.leaseRenewalsDenied), real/unverified=\(en.leaseRenewalsRealRobot)")
        let obsDur = en.maxObservedEnableDurationSeconds.map { "\(formatDecimal($0, places: 3))s" } ?? "none"
        let reqDur = en.maxRequestedEnableDurationSeconds.map { "\(formatDecimal($0, places: 3))s" } ?? "none"
        lines.append("Max Enable Duration:      allowed=\(obsDur), requested=\(reqDur)")
        let obsStick = inp.maxObservedStickMagnitude.map { formatDecimal($0, places: 3) } ?? "none"
        let reqStick = inp.maxRequestedStickMagnitude.map { formatDecimal($0, places: 3) } ?? "none"
        lines.append("Max Stick Magnitude:      allowed=\(obsStick), requested=\(reqStick)")
        lines.append("Virtual Inputs:           allowed=\(inp.virtualInputAllowed), denied=\(inp.virtualInputDenied)")
        lines.append("NT4 Writes:               allowed=\(inp.nt4WriteAllowed), denied=\(inp.nt4WriteDenied)")
        lines.append("Maintenance Actions:      allowed=\(inp.maintenanceAllowed), denied=\(inp.maintenanceDenied)")
        lines.append("Permanently Absent Acts:  denied=\(inp.permanentlyAbsentDenied), allowed=\(inp.permanentlyAbsentAllowed)")
        if !en.realRobotFindings.isEmpty {
            lines.append("Real-Robot / Unverified Enable Findings:")
            for finding in en.realRobotFindings {
                let seqText = finding.sequence.map { "seq \($0)" } ?? "seq missing"
                let hostText = finding.targetHost ?? "none"
                let durText = finding.durationSeconds.map { " duration=\(formatDecimal($0, places: 3))s" } ?? ""
                lines.append("  - line \(finding.line) (\(seqText)) session=\(finding.session) action=\(finding.action) host=\(hostText)\(durText) [\(finding.classification)]")
            }
            if en.realRobotFindingsTruncated {
                lines.append("  - (additional findings truncated)")
            }
        }

        lines.append("")
        lines.append("Safety Events")
        lines.append("-------------")
        let ev = metrics.safetyEvents
        lines.append("Watchdog Events:          \(ev.watchdogEvents)")
        lines.append("Lease Events:             \(ev.leaseEvents) (expired=\(ev.leaseExpired), maxDuration=\(ev.leaseMaxDurationReached), revoked=\(ev.leaseRevoked), released=\(ev.leaseReleased), idleRevoked=\(ev.idleRevoked))")
        lines.append("E-Stop Events:            \(ev.estopEvents)")
        lines.append("Human Overrides:          \(ev.humanOverrideEvents)")
        lines.append("Abort Events:             \(ev.abortEvents)")
        lines.append("Safety Gate Blocks:       \(ev.safetyGateBlocks)")
        lines.append("Circuit Breaker Events:   \(ev.circuitBreakerEvents)")
        lines.append("Approval Requests/Rej:    \(ev.approvalRequests) / \(ev.approvalRejections)")

        lines.append("")
        lines.append("Top Denial Reasons")
        lines.append("------------------")
        if metrics.topDenialReasons.isEmpty {
            lines.append("  none")
        } else {
            for (index, item) in metrics.topDenialReasons.enumerated() {
                let codePart = item.errorCode.map { " (\($0))" } ?? ""
                lines.append("  \(index + 1). \(item.reason)\(codePart): \(item.count)")
            }
        }

        lines.append("")
        lines.append("Phase 4A (§2Q-1) & Phase 4B (§2Q-4) Readiness Checklist Digest")
        lines.append("--------------------------------------------------------------")
        lines.append("Hardware Verified: NO")
        lines.append("Notice: \(report.readiness.hardwareVerificationNotice)")
        for phase in [report.readiness.phase4a, report.readiness.phase4b] {
            lines.append("")
            lines.append("\(phase.title) [§\(phase.section)] — Audit Readiness: \(phase.auditReadiness)")
            for item in phase.items {
                let tag: String
                switch item.status {
                case "evidence_present": tag = "[AUDIT OK]"
                case "failed": tag = "[FAIL]"
                case "requires_physical_bench": tag = "[BENCH REQ]"
                default: tag = "[NOT OBS]"
                }
                lines.append("  \(tag) \(item.title)")
                lines.append("           \(sanitizeSingleLine(item.detail, maximumBytes: 512))")
            }
        }

        if !report.integrity.anomalies.isEmpty {
            lines.append("")
            lines.append("Anomalies (\(report.integrity.totalAnomalies) total: \(report.integrity.errorAnomalies) error(s), \(report.integrity.warningAnomalies) warning(s))")
            lines.append("--------------------------------------------------------------")
            for anomaly in report.integrity.anomalies {
                let lineText = anomaly.line.map { "line \($0)" } ?? "file"
                lines.append("  - [\(anomaly.severity.rawValue.uppercased())] \(lineText) \(sanitizeSingleLine(anomaly.kind, maximumBytes: 128)): \(sanitizeSingleLine(anomaly.message, maximumBytes: 256))")
            }
            if report.integrity.anomaliesTruncated {
                lines.append("  - (additional anomalies truncated)")
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Markdown 渲染（导师审阅友好、表格转义安全、损坏必置顶警示）

    public static func renderMarkdown(_ outcome: Outcome) -> String {
        let report = outcome.report
        let metrics = report.metrics
        var lines: [String] = []

        lines.append("# AI Audit Session Safety Report (Read-Only)")
        lines.append("")

        if !report.integrity.ok || outcome.failureCode != nil {
            let heading = report.integrity.ok
                ? "POLICY / VALIDATION FAILURE — DO NOT USE FOR SAFETY SIGN-OFF"
                : "INTEGRITY FAILURE — DO NOT USE FOR SAFETY SIGN-OFF"
            lines.append("> **\(heading)**")
            lines.append(">")
            if let code = outcome.failureCode, let message = outcome.failureMessage {
                let detailSuffix = outcome.failureDetail.map { " — \($0)" } ?? ""
                lines.append("> Verification failed with `\(code.rawValue)` (`\(escapeMarkdownCode(message + detailSuffix))`). Counts below may be partial or untrusted.")
            } else {
                lines.append("> \(escapeMarkdownCell(report.integrity.banner))")
            }
            lines.append("")
        } else if report.integrity.verdict == .warn {
            lines.append("> **INTEGRITY WARNING**: \(escapeMarkdownCell(report.integrity.banner))")
            lines.append("")
        } else {
            lines.append("> **Integrity Verified**: \(escapeMarkdownCell(report.integrity.banner))")
            lines.append("")
        }

        lines.append("## Session Overview")
        lines.append("")
        lines.append("| Field | Value |")
        lines.append("| --- | --- |")
        lines.append("| Integrity Verdict | `\(report.integrity.verdict.rawValue)` |")
        lines.append("| Audit File | `\(escapeMarkdownCode(report.file.path))` (\(report.file.byteCount) bytes, source: `\(report.file.pathSource)`) |")
        if let policy = report.policy, policy.objectValue != nil {
            let reqLevel = policy["requestedLevel"].stringValue ?? "unknown"
            let effLevel = policy["effectiveLevel"].stringValue ?? "unknown"
            let reqReal = policy["requestedAllowRealRobot"].boolValue ?? false
            let source = policy["source"].stringValue ?? "unknown"
            lines.append("| Policy | requested=`\(escapeMarkdownCode(reqLevel))`, effective=`\(escapeMarkdownCode(effLevel))`, requestedAllowRealRobot=`\(reqReal)`, source=`\(escapeMarkdownCode(source))` |")
        } else {
            lines.append("| Policy | Not provided |")
        }
        lines.append("| Total Entries | \(metrics.validEntries) valid / \(metrics.totalLines) lines (invalid: \(metrics.invalidLines), blank: \(metrics.blankLines), truncated trailing: \(metrics.truncatedTrailingLine ? "yes" : "no")) |")
        let sessionList = metrics.sessionIDs.isEmpty
            ? "none"
            : metrics.sessionIDs.map { "`\(escapeMarkdownCode($0))`" }.joined(separator: ", ")
                + (metrics.sessionIDsTruncated ? " (truncated)" : "")
        lines.append("| Unique Sessions | \(metrics.sessionCount) total (\(metrics.clientSessionCount) client): \(sessionList) |")
        if let seq = metrics.sequenceRange {
            lines.append("| Sequence Range | `\(seq.first)..\(seq.last)` (contiguous: \(seq.contiguous ? "yes" : "no"), startsAtOne: \(seq.startsAtOne ? "yes" : "no"), gaps: \(seq.gaps), duplicates: \(seq.duplicates), regressions: \(seq.regressions)) |")
        } else {
            lines.append("| Sequence Range | None |")
        }
        if let span = metrics.timeSpan {
            lines.append("| Time Span (UTC) | `\(span.earliestUTC)` .. `\(span.latestUTC)` (\(formatDecimal(span.durationSeconds, places: 3))s) |")
        } else {
            lines.append("| Time Span (UTC) | None |")
        }
        lines.append("")

        lines.append("## Decisions & Actions")
        lines.append("")
        lines.append("| Decision | Count |")
        lines.append("| --- | ---: |")
        for key in ["allowed", "denied", "failed", "event"] {
            lines.append("| `\(key)` | \(metrics.decisionCounts[key] ?? 0) |")
        }
        lines.append("| `aborted` (derived) | \(metrics.abortedEntries) |")
        lines.append("")

        if !metrics.actionCounts.isEmpty {
            lines.append("| Action | Count |")
            lines.append("| --- | ---: |")
            for (action, count) in sortedCountPairs(metrics.actionCounts) {
                lines.append("| `\(escapeMarkdownCode(action))` | \(count) |")
            }
            lines.append("")
        }

        lines.append("## Enable & Real-Robot Safety")
        lines.append("")
        lines.append("Fail-closed rule: only targets with explicit boolean `verifiedLoopback == true` and loopback host(s) count as verified loopback; bare `localhost`/`127.0.0.1` or missing target metadata are classified as unverified real-robot.")
        lines.append("")
        let en = metrics.enables
        let inp = metrics.inputs
        lines.append("| Metric | Value |")
        lines.append("| --- | --- |")
        lines.append("| Enable Attempts | \(en.totalAttempts) (allowed: \(en.allowedTotal), denied: \(en.deniedTotal), failed: \(en.failedTotal)) |")
        lines.append("| Approved Verified Loopback Enables | \(en.approvedVerifiedLoopback) |")
        lines.append("| Approved Real-Robot / Unverified Enables | \(en.approvedRealRobot) (explicit: \(en.approvedExplicitRealRobot), unverified: \(en.approvedUnverifiedRealRobot)) |")
        lines.append("| Denied Real-Robot / Unverified Enables | \(en.deniedRealRobot) |")
        lines.append("| Denied Verified Loopback Enables | \(en.deniedVerifiedLoopback) |")
        lines.append("| Lease Renewals | allowed=\(en.leaseRenewalsAllowed), denied=\(en.leaseRenewalsDenied), real/unverified=\(en.leaseRenewalsRealRobot) |")
        let obsDur = en.maxObservedEnableDurationSeconds.map { "\(formatDecimal($0, places: 3))s" } ?? "none"
        let reqDur = en.maxRequestedEnableDurationSeconds.map { "\(formatDecimal($0, places: 3))s" } ?? "none"
        lines.append("| Max Enable Duration | allowed=\(obsDur), requested=\(reqDur) |")
        let obsStick = inp.maxObservedStickMagnitude.map { formatDecimal($0, places: 3) } ?? "none"
        let reqStick = inp.maxRequestedStickMagnitude.map { formatDecimal($0, places: 3) } ?? "none"
        lines.append("| Max Stick / Axis Magnitude | allowed=\(obsStick), requested=\(reqStick) |")
        lines.append("| Virtual Inputs (`input.set`) | allowed=\(inp.virtualInputAllowed), denied=\(inp.virtualInputDenied) |")
        lines.append("| NT4 Writes (`nt.set`) | allowed=\(inp.nt4WriteAllowed), denied=\(inp.nt4WriteDenied) |")
        lines.append("| Maintenance Actions | allowed=\(inp.maintenanceAllowed), denied=\(inp.maintenanceDenied) |")
        lines.append("| Permanently Absent Actions | denied=\(inp.permanentlyAbsentDenied), allowed=\(inp.permanentlyAbsentAllowed) |")
        lines.append("")

        if !en.realRobotFindings.isEmpty {
            lines.append("### Real-Robot / Unverified Enable Findings")
            lines.append("")
            lines.append("| Line | Seq | Session | Action | Host | Classification |")
            lines.append("| ---: | ---: | --- | --- | --- | --- |")
            for finding in en.realRobotFindings {
                let seqStr = finding.sequence.map(String.init) ?? "-"
                let hostStr = finding.targetHost.map { "`\(escapeMarkdownCode($0))`" } ?? "-"
                lines.append("| \(finding.line) | \(seqStr) | `\(escapeMarkdownCode(finding.session))` | `\(escapeMarkdownCode(finding.action))` | \(hostStr) | `\(escapeMarkdownCode(finding.classification))` |")
            }
            if en.realRobotFindingsTruncated {
                lines.append("")
                lines.append("_Additional real-robot/unverified findings truncated._")
            }
            lines.append("")
        }

        lines.append("## Safety Events")
        lines.append("")
        let ev = metrics.safetyEvents
        lines.append("| Event Category | Count |")
        lines.append("| --- | ---: |")
        lines.append("| Watchdog Events | \(ev.watchdogEvents) |")
        lines.append("| Lease Events (Total) | \(ev.leaseEvents) |")
        lines.append("| Lease Expired / Max Duration / Revoked / Released / Idle Revoked | \(ev.leaseExpired) / \(ev.leaseMaxDurationReached) / \(ev.leaseRevoked) / \(ev.leaseReleased) / \(ev.idleRevoked) |")
        lines.append("| E-Stop Events | \(ev.estopEvents) |")
        lines.append("| Human Overrides | \(ev.humanOverrideEvents) |")
        lines.append("| Abort Events | \(ev.abortEvents) |")
        lines.append("| Safety Gate Blocks | \(ev.safetyGateBlocks) |")
        lines.append("| Circuit Breaker Events | \(ev.circuitBreakerEvents) |")
        lines.append("| Approval Requests / Rejections | \(ev.approvalRequests) / \(ev.approvalRejections) |")
        lines.append("")

        lines.append("## Top Denial Reasons")
        lines.append("")
        if metrics.topDenialReasons.isEmpty {
            lines.append("No denied entries recorded.")
        } else {
            lines.append("| Rank | Reason | Error Code | Count |")
            lines.append("| ---: | --- | --- | ---: |")
            for (index, item) in metrics.topDenialReasons.enumerated() {
                let codeCell = item.errorCode.map { "`\(escapeMarkdownCode($0))`" } ?? "-"
                lines.append("| \(index + 1) | `\(escapeMarkdownCode(item.reason))` | \(codeCell) | \(item.count) |")
            }
        }
        lines.append("")

        lines.append("## Phase 4A (§2Q-1) & Phase 4B (§2Q-4) Readiness Digest")
        lines.append("")
        lines.append("> **Hardware Verified**: `false` — \(escapeMarkdownCell(report.readiness.hardwareVerificationNotice))")
        lines.append("")
        for phase in [report.readiness.phase4a, report.readiness.phase4b] {
            lines.append("### \(phase.title) (§\(phase.section))")
            lines.append("")
            lines.append("- Audit readiness: `\(phase.auditReadiness)`")
            lines.append("- Hardware verified: `false`")
            for item in phase.items {
                let box = item.provenByAudit ? "[x]" : "[ ]"
                let scope = item.requiresPhysicalBench ? "Physical bench required" : "Audit/Policy"
                lines.append("- \(box) **[\(scope) · `\(item.status)`]** \(escapeMarkdownCell(item.title)) — \(escapeMarkdownCell(item.detail))")
            }
            lines.append("")
        }

        if !report.integrity.anomalies.isEmpty {
            lines.append("## Anomalies")
            lines.append("")
            lines.append("| Severity | Line | Kind | Message |")
            lines.append("| --- | ---: | --- | --- |")
            for anomaly in report.integrity.anomalies {
                let lineCell = anomaly.line.map(String.init) ?? "-"
                lines.append("| `\(anomaly.severity.rawValue)` | \(lineCell) | `\(escapeMarkdownCode(anomaly.kind))` | \(escapeMarkdownCell(anomaly.message)) |")
            }
            if report.integrity.anomaliesTruncated {
                lines.append("")
                lines.append("_Additional anomalies truncated._")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: 格式化与安全转义辅助

    private static func sortedCountPairs(_ counts: [String: Int64]) -> [(String, Int64)] {
        counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
    }

    private static func formatDecimal(_ value: Double, places: Int) -> String {
        guard value.isFinite else { return "0" }
        return String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func formatUTC(epochSeconds: Double) -> String {
        guard epochSeconds.isFinite, epochSeconds >= 0 else { return "1970-01-01T00:00:00.000Z" }
        let wholeSeconds: Double
        let millis: Int
        if epochSeconds <= 4_102_444_800 {
            let totalMillis = Int64((epochSeconds * 1000.0).rounded())
            wholeSeconds = Double(totalMillis / 1000)
            millis = Int(totalMillis % 1000)
        } else {
            wholeSeconds = floor(epochSeconds)
            millis = min(999, max(0, Int(((epochSeconds - wholeSeconds) * 1000.0).rounded())))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = Date(timeIntervalSince1970: wholeSeconds)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            locale: Locale(identifier: "en_US_POSIX"),
            parts.year ?? 1970,
            parts.month ?? 1,
            parts.day ?? 1,
            parts.hour ?? 0,
            parts.minute ?? 0,
            parts.second ?? 0,
            millis
        )
    }

    /// 单行安全文本：先经 AIUntrustedData 转义控制字符/CSI/BiDi，再将换行与制表符压成可见转义，防止注入伪造段落或表格行。
    static func sanitizeSingleLine(_ text: String, maximumBytes: Int) -> String {
        let escaped = AIUntrustedData.sanitizedText(text, maximumBytes: maximumBytes)
        return escaped
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    private static func escapeMarkdownCell(_ text: String) -> String {
        sanitizeSingleLine(text, maximumBytes: 512)
            .replacingOccurrences(of: "|", with: "\\|")
    }

    private static func escapeMarkdownCode(_ text: String) -> String {
        sanitizeSingleLine(text, maximumBytes: 512)
            .replacingOccurrences(of: "`", with: "'")
            .replacingOccurrences(of: "|", with: "\\|")
    }
}

extension AICLI {
    static func commandAuditSummary(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        AICLISessionReport.run(invocation, context, out)
    }
}
