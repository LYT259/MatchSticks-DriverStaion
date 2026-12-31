import Foundation

// MARK: - AI CLI 只读自检与诊断（doctor 子命令）
//
// 严格只读：
// - 不使能机器人、不申请或续约租约、不写 NetworkTables、不修改策略文件、不写入审计日志、不启动守护进程或仿真器；
// - 策略加载复用 AIPolicyFile.load，保留符号链接、未知键、非法类型等 fail-closed 行为；
// - 宿主探测复用 AIIPCClient，有界短超时，只调用只读 schema / status RPC；
// - 不直接调用任何 C 套接字 API（满足 socketCompatBoundary），不使用 tr()（满足 localizationSourceCoverage）。

public enum AICLIDoctor {
    public static let reportVersion: Int64 = 1
    public static let defaultTimeoutMs: Int64 = 1_000
    public static let minimumTimeoutMs: Int64 = 100
    public static let maximumTimeoutMs: Int64 = 5_000

    public enum Verdict: String, Sendable, Equatable, CaseIterable {
        case pass
        case warn
        case fail
    }

    public struct CheckResult: Sendable, Equatable {
        public let id: String
        public let verdict: Verdict
        public let reason: String
        public let details: AIJSON

        public var json: AIJSON {
            [
                "id": .string(id),
                "verdict": .string(verdict.rawValue),
                "reason": .string(reason),
                "details": details,
            ]
        }
    }

    public struct Report: Sendable, Equatable {
        public let verdict: Verdict
        public let readyForSimulation: Bool
        public let requireHost: Bool
        public let policy: CheckResult
        public let host: CheckResult
        public let environment: CheckResult

        public var checks: [CheckResult] { [policy, host, environment] }

        public var json: AIJSON {
            let passCount = Int64(checks.filter { $0.verdict == .pass }.count)
            let warnCount = Int64(checks.filter { $0.verdict == .warn }.count)
            let failCount = Int64(checks.filter { $0.verdict == .fail }.count)
            return [
                "doctorVersion": .int(AICLIDoctor.reportVersion),
                "readOnly": true,
                "verdict": .string(verdict.rawValue),
                "readyForSimulation": .bool(readyForSimulation),
                "requireHost": .bool(requireHost),
                "summary": [
                    "pass": .int(passCount),
                    "warn": .int(warnCount),
                    "fail": .int(failCount),
                ],
                "checks": .array(checks.map(\.json)),
                "policy": policy.details,
                "host": host.details,
                "environment": environment.details,
            ]
        }
    }

    /// 认识的 AI / IPC / 数据目录环境变量。
    static let recognizedAIEnvironmentKeys: Set<String> = [
        AIPolicyFile.pathEnvironment,
        AILocalEndpoint.directoryEnvironment,
        AILocalEndpoint.pipeEnvironment,
        AILocalEndpoint.tokenEnvironment,
        AILocalEndpoint.headlessTokenEnvironment,
        AppSupportDirectory.overrideEnvironmentKey,
    ]

    /// 常见拼写偏差或历史前缀：宿主不会读取，设了容易误以为生效。
    static let suspectUnknownEnvironmentKeys: [String] = [
        "MATCHSTICKS_DRIVER_STATION_AI_POLICY_FILE",
        "MATCHSTICKS_DS_AI_POLICY_FILE",
        "GHDS_AI_POLICY_FILE",
        "MATCHSTICKS_DRIVER_STAION_AI_IPC_DIR",
        "MATCHSTICKS_DRIVER_STATION_AI_IPC_DIR",
        "MATCHSTICKS_DRIVER_STAION_AI_IPC_PIPE",
        "MATCHSTICKS_DRIVER_STAION_AI_IPC_TOKEN",
        "MATCHSTICKS_DRIVER_STAION_AI_IPC_HEADLESS_TOKEN",
        "MATCHSTICKS_DRIVER_STATION_APPLICATION_SUPPORT",
        "MATCHSTICKS_DS_APPLICATION_SUPPORT",
        "GHDS_APPLICATION_SUPPORT",
        "AI_POLICY_FILE",
        "MSDS_AI_POLICY_FILE",
        "MSDS_AI_SOCKET",
        "MSDS_AI_ENDPOINT",
    ]

    static let aiEnvironmentPrefixes: [String] = [
        "MSDS_AI_",
        "MATCHSTICKS_DS_AI_",
        "MATCHSTICKS_DRIVER_STAION_AI_",
        "MATCHSTICKS_DRIVER_STATION_AI_",
        "GHDS_AI_",
    ]

    // MARK: 入口

    static func run(_ invocation: AICLI.Invocation, _ context: AICLI.Context, _ out: AICLI.Emitter) -> Int32 {
        // 1. 解析并校验 doctor 选项（任何非法参数先于文件与 IPC 访问直接 fail-closed）
        let timeoutMs: Int64
        do {
            timeoutMs = try invocation.integer("timeout-ms", default: defaultTimeoutMs,
                                               range: minimumTimeoutMs...maximumTimeoutMs)
        } catch let failure as AICLI.Failure {
            return out.fail(failure)
        } catch {
            return out.fail(AICLI.Failure(code: .internalError, message: "internal_error"))
        }

        let policyFlag = invocation.values["policy"]
        if let policyFlag {
            let trimmed = policyFlag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !policyFlag.utf8.contains(0) else {
                return out.fail(AICLI.Failure(code: .invalidArgument, message: "option_--policy_is_empty"))
            }
        }

        let socketFlag = invocation.values["socket"]
        if let socketFlag {
            guard !socketFlag.isEmpty, !socketFlag.utf8.contains(0) else {
                return out.fail(AICLI.Failure(code: .invalidArgument, message: "option_--socket_is_empty"))
            }
        }
        let endpointFlag = invocation.values["endpoint"]
        if let socketFlag, let endpointFlag, socketFlag != endpointFlag {
            return out.fail(AICLI.Failure(code: .invalidArgument, message: "conflicting_socket_and_endpoint"))
        }

        let explicitAddress = socketFlag ?? endpointFlag
        let explicitAddressSource: String
        if socketFlag != nil {
            explicitAddressSource = "socket_flag"
        } else if endpointFlag != nil {
            explicitAddressSource = "endpoint_flag"
        } else {
            explicitAddressSource = "default"
        }

        if let explicitAddress {
            do {
                try AILocalEndpoint(address: explicitAddress).validated()
            } catch let defect as AILocalEndpoint.Defect {
                return out.fail(AICLI.hostFailure(.invalidEndpoint(defect)))
            } catch {
                return out.fail(AICLI.Failure(code: .invalidArgument, message: "invalid_endpoint"))
            }
        }

        let requireHost = invocation.flags.contains("require-host")

        // 2. 三项只读检查：策略文件、宿主 IPC 连通与状态、CLI 二进制与环境
        let policyOutcome = inspectPolicy(explicitFlagPath: policyFlag, environment: context.environment)
        let hostOutcome = inspectHost(
            explicitAddress: explicitAddress,
            explicitAddressSource: explicitAddressSource,
            tokenFile: invocation.values["token-file"],
            timeoutMs: timeoutMs,
            requireHost: requireHost,
            environment: context.environment
        )
        let environmentCheck = inspectEnvironment(
            explicitPolicyPath: policyFlag,
            explicitAddress: explicitAddress,
            context: context
        )

        let checks = [policyOutcome.check, hostOutcome.check, environmentCheck]
        let overallVerdict: Verdict
        if checks.contains(where: { $0.verdict == .fail }) {
            overallVerdict = .fail
        } else if checks.contains(where: { $0.verdict == .warn }) {
            overallVerdict = .warn
        } else {
            overallVerdict = .pass
        }

        let readyForSimulation = policyOutcome.simulationPermitted
            && hostOutcome.readyForSimulation
            && environmentCheck.verdict != .fail

        let report = Report(
            verdict: overallVerdict,
            readyForSimulation: readyForSimulation,
            requireHost: requireHost,
            policy: policyOutcome.check,
            host: hostOutcome.check,
            environment: environmentCheck
        )

        if let critical = policyOutcome.criticalFailure ?? hostOutcome.criticalFailure {
            return out.fail(critical, data: ["result": report.json])
        }
        return out.succeed(report.json)
    }

    // MARK: 1. 策略文件只读自检

    private struct PolicyOutcome {
        let check: CheckResult
        let simulationPermitted: Bool
        let criticalFailure: AICLI.Failure?
    }

    private static func inspectPolicy(
        explicitFlagPath: String?,
        environment: (String) -> String?,
        fileManager: FileManager = .default
    ) -> PolicyOutcome {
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

        // 显式指定了 --policy 或策略环境变量但文件不存在：不静默抬回 simOnly，按 fail-closed 收口
        if pathSource != "default", loaded.source == .default {
            let fallback = AIPolicyFile.failedClosed
            let details = policyDetailsJSON(
                source: AIPolicyFile.Source.failedClosed.rawValue,
                path: targetPath,
                pathSource: pathSource,
                effectivePolicy: fallback,
                requestedPolicy: nil,
                clampedToCeiling: false,
                simulationPermitted: false,
                defect: "policy_file_not_found"
            )
            return PolicyOutcome(
                check: CheckResult(id: "policy", verdict: .fail, reason: "policy_file_not_found", details: details),
                simulationPermitted: false,
                criticalFailure: AICLI.Failure(code: .notFound, message: "policy_file_not_found")
            )
        }

        if loaded.source == .failedClosed {
            let defect = loaded.defect ?? "policy_file_invalid"
            let details = policyDetailsJSON(
                source: loaded.source.rawValue,
                path: targetPath,
                pathSource: pathSource,
                effectivePolicy: loaded.policy,
                requestedPolicy: nil,
                clampedToCeiling: false,
                simulationPermitted: false,
                defect: defect
            )
            let code = policyFailureCode(for: defect)
            return PolicyOutcome(
                check: CheckResult(id: "policy", verdict: .fail, reason: defect, details: details),
                simulationPermitted: false,
                criticalFailure: AICLI.Failure(code: code, message: defect)
            )
        }

        // 文件解析成功时，再只读解码一次原始声明以判断是否触及无头天花板钳制（最终生效策略始终以 loaded.policy 为准）
        var requestedPolicy: AIPolicy?
        var clampedToCeiling = false
        let targetURL = URL(fileURLWithPath: targetPath)
        if loaded.source == .file, !AISafePath.isSymbolicLink(targetURL),
           let rawData = fileManager.contents(atPath: targetPath),
           case .success(let decoded) = AIPolicyFile.decode(rawData) {
            requestedPolicy = decoded
            clampedToCeiling = !AIHeadlessCeiling.isWithinCeiling(decoded)
        }

        let effective = loaded.policy
        let guardrails = effective.guardrails
        let failSafe = !guardrails.allowRealRobot && !guardrails.allowRestartRobotCode && !guardrails.allowRebootRoboRIO
        let simulationPermitted = effective.level >= .simOnly
            && !guardrails.allowRealRobot
            && guardrails.maxEnableDurationSeconds > 0
            && !guardrails.allowedModes.isEmpty

        let verdict: Verdict
        let reason: String
        if !failSafe {
            verdict = .warn
            reason = "policy_not_fail_safe"
        } else if clampedToCeiling {
            verdict = .warn
            reason = "policy_clamped_to_sim_only_ceiling"
        } else if !simulationPermitted {
            switch effective.level {
            case .off:
                verdict = .warn
                reason = "policy_level_off"
            case .readOnly:
                verdict = .warn
                reason = "policy_level_read_only"
            default:
                verdict = .warn
                reason = "policy_simulation_control_restricted"
            }
        } else {
            verdict = .pass
            reason = loaded.source == .file ? "policy_file_valid_sim_only" : "policy_default_sim_only"
        }

        let details = policyDetailsJSON(
            source: loaded.source.rawValue,
            path: targetPath,
            pathSource: pathSource,
            effectivePolicy: effective,
            requestedPolicy: requestedPolicy,
            clampedToCeiling: clampedToCeiling,
            simulationPermitted: simulationPermitted,
            defect: nil
        )
        return PolicyOutcome(
            check: CheckResult(id: "policy", verdict: verdict, reason: reason, details: details),
            simulationPermitted: simulationPermitted,
            criticalFailure: nil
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
        simulationPermitted: Bool,
        defect: String?
    ) -> AIJSON {
        let guardrails = effectivePolicy.guardrails
        let failSafe = !guardrails.allowRealRobot && !guardrails.allowRestartRobotCode && !guardrails.allowRebootRoboRIO
        let postureSummary: String
        if !failSafe {
            postureSummary = "elevated"
        } else {
            switch effectivePolicy.level {
            case .off: postureSummary = "fail_safe_off"
            case .readOnly: postureSummary = "fail_safe_read_only"
            case .simOnly: postureSummary = "fail_safe_simulation_only"
            default: postureSummary = "fail_safe_restricted"
            }
        }
        return [
            "source": .string(source),
            "path": .string(path),
            "pathSource": .string(pathSource),
            "effectiveLevel": .string(effectivePolicy.level.rawValue),
            "requestedLevel": .string((requestedPolicy ?? effectivePolicy).level.rawValue),
            "ceiling": .string(AIHeadlessCeiling.name(for: AIHeadlessCeiling.maximumLevel)),
            "clampedToCeiling": .bool(clampedToCeiling),
            "allowRealRobot": .bool(guardrails.allowRealRobot),
            "requestedAllowRealRobot": .bool(requestedPolicy?.guardrails.allowRealRobot ?? guardrails.allowRealRobot),
            "failSafePosture": .bool(failSafe),
            "postureSummary": .string(postureSummary),
            "maxStickMagnitude": .double(guardrails.maxStickMagnitude),
            "maxEnableDurationSeconds": .double(guardrails.maxEnableDurationSeconds),
            "leaseIntervalSeconds": .double(guardrails.leaseIntervalSeconds),
            "idleRevokeSeconds": .double(guardrails.idleRevokeSeconds),
            "allowedModes": .array(AIRobotMode.allCases.filter { guardrails.allowedModes.contains($0) }.map { .string($0.rawValue) }),
            "allowVirtualInput": .bool(guardrails.allowVirtualInput),
            "allowNT4Write": .bool(guardrails.allowNT4Write),
            "nt4WritePrefixAllowlist": .array(guardrails.nt4WritePrefixAllowlist.map(AIJSON.string)),
            "allowRestartRobotCode": .bool(guardrails.allowRestartRobotCode),
            "allowRebootRoboRIO": .bool(guardrails.allowRebootRoboRIO),
            "simulationPermitted": .bool(simulationPermitted),
            "defect": defect.map(AIJSON.string) ?? .null,
        ]
    }

    // MARK: 2. 宿主 IPC 连通性与状态只读探测

    private struct HostOutcome {
        let check: CheckResult
        let readyForSimulation: Bool
        let criticalFailure: AICLI.Failure?
    }

    private static func inspectHost(
        explicitAddress: String?,
        explicitAddressSource: String,
        tokenFile: String?,
        timeoutMs: Int64,
        requireHost: Bool,
        environment: (String) -> String?
    ) -> HostOutcome {
        let attempt = probeHostConnection(
            explicitAddress: explicitAddress,
            explicitAddressSource: explicitAddressSource,
            tokenFile: tokenFile,
            timeoutMs: timeoutMs,
            environment: environment
        )

        switch attempt {
        case .failure(let probed):
            let failure = probed.failure
            let isUnreachable = failure.code == .unavailable || failure.code == .timeout
            let isOff = failure.code == .deniedByPolicy && failure.message == "ai_interface_off"
            let isTrustOrProtocol = failure.code == .unauthorized || failure.code == .protocolMismatch
            let reachable = isOff || failure.message == "protocol_version_mismatch" || failure.message == "session_token_rejected"

            let verdict: Verdict
            let reason: String
            let critical: AICLI.Failure?
            if isTrustOrProtocol {
                verdict = .fail
                reason = failure.message
                critical = failure
            } else if isOff {
                verdict = requireHost ? .fail : .warn
                reason = "host_ai_interface_off"
                critical = requireHost ? failure : nil
            } else if isUnreachable {
                verdict = requireHost ? .fail : .warn
                reason = requireHost ? "host_unreachable_required" : "host_unreachable"
                critical = requireHost ? failure : nil
            } else {
                verdict = requireHost ? .fail : .warn
                reason = failure.message
                critical = requireHost ? failure : nil
            }

            let details: AIJSON = [
                "reachable": .bool(reachable),
                "endpoint": .string(probed.endpoint.address),
                "endpointSource": .string(probed.endpointSource),
                "timeoutMs": .int(timeoutMs),
                "protocolVersion": .null,
                "schemaVersion": .null,
                "hostKind": .null,
                "hostCeiling": .null,
                "controlBackendAttached": .null,
                "hostConfiguredLevel": isOff ? .string("off") : .null,
                "hostEffectiveLevel": isOff ? .string("off") : .null,
                "hostAllowRealRobot": .null,
                "statusAvailable": false,
                "robotConnected": .null,
                "robotEnabled": .null,
                "activeMode": .null,
                "estopEngaged": .null,
                "remoteEstopReported": .null,
                "watchdogHealthy": .null,
                "globalStopReady": .null,
                "paused": .null,
                "auditWriteHealthy": .null,
                "auditStatus": .string("not_reported"),
                "hostPolicySource": .null,
                "errorCode": .string(failure.code.rawValue),
                "errorMessage": .string(failure.message),
                "errorDetail": failure.detail.map(AIJSON.string) ?? .null,
            ]
            return HostOutcome(
                check: CheckResult(id: "host", verdict: verdict, reason: reason, details: details),
                readyForSimulation: false,
                criticalFailure: critical
            )

        case .success(let connected):
            let client = connected.client
            defer { client.close() }

            let handshake = client.handshake ?? [:]
            let protocolVersion = handshake["protocol"].intValue
            let hostPolicy = handshake["policy"]
            let hostConfiguredLevel = hostPolicy["configuredLevel"].stringValue
            let hostEffectiveLevel = hostPolicy["effectiveLevel"].stringValue ?? hostConfiguredLevel
            let hostAllowRealRobot = hostPolicy["policy"]["guardrails"]["allowRealRobot"].boolValue

            // 只读 RPC：schema 与 status（绝不调用任何控制或写方法）
            let schemaResult = try? client.call("schema")
            let schemaVersion = schemaResult?["protocol"].intValue ?? protocolVersion
            let hostCeiling = schemaResult?["ceiling"].stringValue ?? hostPolicy["ceiling"].stringValue
            let controlBackendAttached = schemaResult.map { $0["control"] != .null }

            let snapshot: AIJSON
            var statusFailure: AICLI.Failure?
            do {
                let response = try client.call("status")
                snapshot = response["snapshot"]
            } catch let failure as AIIPCClient.Failure {
                snapshot = .null
                statusFailure = AICLI.hostFailure(failure)
            } catch {
                snapshot = .null
                statusFailure = AICLI.Failure(code: .internalError, message: "internal_error")
            }

            let statusAvailable = statusFailure == nil && snapshot.objectValue != nil
            let hostKind = extractHostKind(snapshot: snapshot, hostPolicy: hostPolicy)
            let robotConnected = snapshot["robot"]["connected"].boolValue ?? snapshot["connected"].boolValue
            let robotEnabled = snapshot["control"]["enabled"].boolValue
                ?? snapshot["robot"]["enabledReported"].boolValue
                ?? snapshot["robot"]["enabled"].boolValue
                ?? snapshot["enabled"].boolValue
            let activeMode = extractActiveMode(snapshot: snapshot)
            let estopEngaged = snapshot["estop"].boolValue ?? snapshot["safety"]["estop"].boolValue
            let remoteEstopReported = snapshot["robot"]["estopReported"].boolValue
                ?? snapshot["remoteEstop"].boolValue
                ?? snapshot["safety"]["remoteEstop"].boolValue
            let watchdogHealthy = snapshot["watchdogHealthy"].boolValue ?? snapshot["safety"]["watchdogHealthy"].boolValue
            let globalStopReady = snapshot["globalStopReady"].boolValue ?? snapshot["safety"]["globalStopReady"].boolValue
            let paused = snapshot["paused"].boolValue ?? snapshot["safety"]["paused"].boolValue
            let auditWriteHealthy = snapshot["audit"]["writeHealthy"].boolValue
                ?? snapshot["audit"]["healthy"].boolValue
                ?? snapshot["auditWriteHealthy"].boolValue
            let auditStatus: String
            if let auditWriteHealthy {
                auditStatus = auditWriteHealthy ? "healthy" : "unhealthy"
            } else {
                auditStatus = "not_reported"
            }
            let hostPolicySource = snapshot["policySource"].objectValue != nil ? snapshot["policySource"] : .null

            let verdict: Verdict
            let reason: String
            let readyForSimulation: Bool
            let critical: AICLI.Failure?

            if let statusFailure {
                if statusFailure.message == "status_source_not_attached" {
                    verdict = requireHost ? .fail : .warn
                    reason = "status_source_not_attached"
                    readyForSimulation = false
                    critical = requireHost ? statusFailure : nil
                } else if statusFailure.code == .unauthorized || statusFailure.code == .protocolMismatch {
                    verdict = .fail
                    reason = statusFailure.message
                    readyForSimulation = false
                    critical = statusFailure
                } else {
                    verdict = requireHost ? .fail : .warn
                    reason = statusFailure.message
                    readyForSimulation = false
                    critical = requireHost ? statusFailure : nil
                }
            } else if estopEngaged == true || remoteEstopReported == true {
                let codeReason = estopEngaged == true ? "estop_engaged" : "remote_estop_reported"
                verdict = .fail
                reason = codeReason
                readyForSimulation = false
                critical = AICLI.Failure(code: .blockedBySafetyGate, message: codeReason)
            } else if watchdogHealthy == false {
                verdict = .fail
                reason = "watchdog_unhealthy"
                readyForSimulation = false
                critical = AICLI.Failure(code: .blockedBySafetyGate, message: "watchdog_unhealthy")
            } else if auditWriteHealthy == false {
                verdict = .fail
                reason = "audit_write_unhealthy"
                readyForSimulation = false
                critical = AICLI.Failure(code: .unavailable, message: "audit_write_unhealthy")
            } else if hostPolicySource["source"].stringValue == "failedClosed" {
                let defect = hostPolicySource["defect"].stringValue ?? "host_policy_failed_closed"
                verdict = .fail
                reason = "host_policy_failed_closed"
                readyForSimulation = false
                critical = AICLI.Failure(code: policyFailureCode(for: defect), message: defect)
            } else if hostAllowRealRobot == true {
                verdict = .warn
                reason = "host_allows_real_robot"
                readyForSimulation = false
                critical = nil
            } else if hostEffectiveLevel == AIPermissionLevel.off.rawValue {
                verdict = requireHost ? .fail : .warn
                reason = "host_policy_off"
                readyForSimulation = false
                critical = requireHost ? AICLI.Failure(code: .deniedByPolicy, message: "ai_interface_off") : nil
            } else if hostEffectiveLevel == AIPermissionLevel.readOnly.rawValue {
                verdict = .warn
                reason = "host_policy_read_only"
                readyForSimulation = false
                critical = nil
            } else if paused == true {
                verdict = .warn
                reason = "host_paused_by_human"
                readyForSimulation = false
                critical = nil
            } else {
                verdict = .pass
                reason = "host_reachable_ready"
                readyForSimulation = true
                critical = nil
            }

            let details: AIJSON = [
                "reachable": true,
                "endpoint": .string(connected.endpoint.address),
                "endpointSource": .string(connected.endpointSource),
                "timeoutMs": .int(timeoutMs),
                "protocolVersion": protocolVersion.map(AIJSON.int) ?? .null,
                "schemaVersion": schemaVersion.map(AIJSON.int) ?? .null,
                "hostKind": .string(hostKind),
                "hostCeiling": hostCeiling.map(AIJSON.string) ?? .null,
                "controlBackendAttached": controlBackendAttached.map(AIJSON.bool) ?? .null,
                "hostConfiguredLevel": hostConfiguredLevel.map(AIJSON.string) ?? .null,
                "hostEffectiveLevel": hostEffectiveLevel.map(AIJSON.string) ?? .null,
                "hostAllowRealRobot": hostAllowRealRobot.map(AIJSON.bool) ?? .null,
                "statusAvailable": .bool(statusAvailable),
                "robotConnected": robotConnected.map(AIJSON.bool) ?? .null,
                "robotEnabled": robotEnabled.map(AIJSON.bool) ?? .null,
                "activeMode": activeMode.map(AIJSON.string) ?? .null,
                "estopEngaged": estopEngaged.map(AIJSON.bool) ?? .null,
                "remoteEstopReported": remoteEstopReported.map(AIJSON.bool) ?? .null,
                "watchdogHealthy": watchdogHealthy.map(AIJSON.bool) ?? .null,
                "globalStopReady": globalStopReady.map(AIJSON.bool) ?? .null,
                "paused": paused.map(AIJSON.bool) ?? .null,
                "auditWriteHealthy": auditWriteHealthy.map(AIJSON.bool) ?? .null,
                "auditStatus": .string(auditStatus),
                "hostPolicySource": hostPolicySource,
                "errorCode": statusFailure.map { .string($0.code.rawValue) } ?? .null,
                "errorMessage": statusFailure.map { .string($0.message) } ?? .null,
                "errorDetail": statusFailure?.detail.map(AIJSON.string) ?? .null,
            ]
            return HostOutcome(
                check: CheckResult(id: "host", verdict: verdict, reason: reason, details: details),
                readyForSimulation: readyForSimulation,
                criticalFailure: critical
            )
        }
    }

    private struct ConnectedProbe {
        let client: AIIPCClient
        let endpoint: AILocalEndpoint
        let endpointSource: String
    }

    private struct FailedProbe: Error {
        let failure: AICLI.Failure
        let endpoint: AILocalEndpoint
        let endpointSource: String
    }

    private static func probeHostConnection(
        explicitAddress: String?,
        explicitAddressSource: String,
        tokenFile: String?,
        timeoutMs: Int64,
        environment: (String) -> String?
    ) -> Result<ConnectedProbe, FailedProbe> {
        func dial(_ endpoint: AILocalEndpoint, tokenPath: String?, source: String) -> Result<ConnectedProbe, FailedProbe> {
            var options = AIIPCClient.Options()
            options.tokenFilePath = tokenPath
            options.connectTimeoutMs = Int(timeoutMs)
            options.requestTimeoutMs = Int(timeoutMs)
            let client = AIIPCClient(endpoint: endpoint, options: options)
            do {
                try client.connect()
                return .success(ConnectedProbe(client: client, endpoint: endpoint, endpointSource: source))
            } catch let failure as AIIPCClient.Failure {
                return .failure(FailedProbe(failure: AICLI.hostFailure(failure), endpoint: endpoint, endpointSource: source))
            } catch {
                return .failure(FailedProbe(failure: AICLI.Failure(code: .internalError, message: "internal_error"),
                                            endpoint: endpoint, endpointSource: source))
            }
        }

        if let explicitAddress {
            let named = AILocalEndpoint(address: explicitAddress)
            let headless = AILocalEndpoint.headless(environment: environment)
            let resolvedToken = tokenFile ?? (named == headless
                ? named.headlessTokenFilePath(environment: environment)
                : named.tokenFilePath(environment: environment))
            return dial(named, tokenPath: resolvedToken, source: explicitAddressSource)
        }

        let desktop = AILocalEndpoint.default(environment: environment)
        let desktopToken = tokenFile ?? desktop.tokenFilePath(environment: environment)
        switch dial(desktop, tokenPath: desktopToken, source: "default_desktop") {
        case .success(let connected):
            return .success(connected)
        case .failure(let desktopFailure) where desktopFailure.failure.message == "desktop_host_not_running":
            let headless = AILocalEndpoint.headless(environment: environment)
            let headlessToken = tokenFile ?? headless.headlessTokenFilePath(environment: environment)
            switch dial(headless, tokenPath: headlessToken, source: "default_headless") {
            case .success(let connected):
                return .success(connected)
            case .failure(let headlessFailure) where headlessFailure.failure.message == "desktop_host_not_running":
                return .failure(FailedProbe(failure: headlessFailure.failure, endpoint: headless, endpointSource: "default_auto"))
            case .failure(let other):
                return .failure(other)
            }
        case .failure(let other):
            return .failure(other)
        }
    }

    private static func extractHostKind(snapshot: AIJSON, hostPolicy: AIJSON) -> String {
        if let kind = snapshot["host"].stringValue, !kind.isEmpty { return kind }
        if hostPolicy["desktop"].boolValue == true { return "desktop" }
        return "ipc"
    }

    private static func extractActiveMode(snapshot: AIJSON) -> String? {
        if let mode = snapshot["control"]["mode"].stringValue { return mode }
        if let mode = snapshot["robot"]["mode"].stringValue { return mode }
        if let mode = snapshot["mode"].stringValue { return mode }
        if let raw = snapshot["mode"].intValue { return niModeName(raw) }
        if let raw = snapshot["safety"]["mode"].intValue { return niModeName(raw) }
        return nil
    }

    private static func niModeName(_ raw: Int64) -> String? {
        switch raw {
        case Int64(NIMode.teleoperated.rawValue): return "teleop"
        case Int64(NIMode.test.rawValue): return "test"
        case Int64(NIMode.autonomous.rawValue): return "autonomous"
        default: return nil
        }
    }

    // MARK: 3. CLI 二进制与环境只读自检

    private static func inspectEnvironment(
        explicitPolicyPath: String?,
        explicitAddress: String?,
        context: AICLI.Context,
        fileManager: FileManager = .default
    ) -> CheckResult {
        var activeOverrides: [String] = []
        var unknownOverrides: [String] = []
        var conflictingOverrides: [String] = []
        var warnings: [String] = []

        for key in recognizedAIEnvironmentKeys.sorted() {
            if let value = context.environment(key) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    warnings.append("empty_env_override:\(key)")
                } else {
                    activeOverrides.append(key)
                }
            }
        }

        // 检查常见误拼写 / 历史前缀环境变量
        var unknownSet = Set<String>()
        for key in suspectUnknownEnvironmentKeys {
            if context.environment(key) != nil {
                unknownSet.insert(key)
            }
        }
        // 如调用方提供了键列表，额外扫描全部未登记的 AI 前缀环境变量
        if let keys = context.environmentKeys?() {
            for key in keys {
                guard !recognizedAIEnvironmentKeys.contains(key) else { continue }
                if aiEnvironmentPrefixes.contains(where: { key.hasPrefix($0) }) {
                    unknownSet.insert(key)
                }
            }
        }
        unknownOverrides = unknownSet.sorted()

        // 冲突与平台不匹配检查
        let ipcDir = nonEmpty(context.environment(AILocalEndpoint.directoryEnvironment))
        let ipcPipe = nonEmpty(context.environment(AILocalEndpoint.pipeEnvironment))
        if ipcDir != nil && ipcPipe != nil {
            conflictingOverrides.append("conflicting_ipc_dir_and_pipe")
        }
        #if os(Windows)
        if ipcDir != nil {
            warnings.append("unix_ipc_dir_ignored_on_windows")
        }
        #else
        if ipcPipe != nil {
            warnings.append("windows_ipc_pipe_ignored_on_unix")
        }
        if let ipcDir, !ipcDir.hasPrefix("/") {
            warnings.append("ipc_dir_not_absolute")
        }
        #endif

        let envPolicy = nonEmpty(context.environment(AIPolicyFile.pathEnvironment))
        if let explicitPolicyPath, let envPolicy {
            let flagExpanded = (explicitPolicyPath as NSString).expandingTildeInPath
            let envExpanded = (envPolicy as NSString).expandingTildeInPath
            if flagExpanded != envExpanded {
                conflictingOverrides.append("policy_flag_overrides_env")
            }
        }

        let desktopToken = nonEmpty(context.environment(AILocalEndpoint.tokenEnvironment))
        let headlessToken = nonEmpty(context.environment(AILocalEndpoint.headlessTokenEnvironment))
        if let desktopToken, let headlessToken, desktopToken == headlessToken {
            conflictingOverrides.append("shared_desktop_and_headless_token_path")
        }

        let executable = context.executablePath ?? Bundle.main.executablePath
        let executableAvailable = executable.map { fileManager.isExecutableFile(atPath: $0) } ?? false
        let executableIsSymlink = executable.map { AISafePath.isSymbolicLink(URL(fileURLWithPath: $0)) } ?? false
        let executableRecognized = executable.map {
            AICLI.daemonExecutableNames.contains(URL(fileURLWithPath: $0).lastPathComponent)
        } ?? false
        if context.executablePath != nil && !executableAvailable {
            warnings.append("cli_executable_not_available")
        }

        let hasIssues = !unknownOverrides.isEmpty || !conflictingOverrides.isEmpty || !warnings.isEmpty
        let verdict: Verdict = hasIssues ? .warn : .pass
        let reason: String
        if !conflictingOverrides.isEmpty {
            reason = "conflicting_env_overrides"
        } else if !unknownOverrides.isEmpty {
            reason = "unknown_env_overrides"
        } else if !warnings.isEmpty {
            reason = "environment_warnings"
        } else {
            reason = "environment_clean"
        }

        let details: AIJSON = [
            "cliName": .string(AICLI.name),
            "cliVersion": .string(AICLI.version),
            "protocolVersion": .int(AIIPC.protocolVersion),
            "ceiling": .string(AIHeadlessCeiling.name(for: AIIPC.controlCeiling)),
            "readOnly": true,
            "executableRecognized": .bool(executableRecognized),
            "executableAvailable": .bool(executableAvailable),
            "executableIsSymlink": .bool(executableIsSymlink),
            "explicitSocketUsed": .bool(explicitAddress != nil),
            "activeOverrides": .array(activeOverrides.map(AIJSON.string)),
            "unknownOverrides": .array(unknownOverrides.map(AIJSON.string)),
            "conflictingOverrides": .array(conflictingOverrides.map(AIJSON.string)),
            "warnings": .array(warnings.map(AIJSON.string)),
        ]
        return CheckResult(id: "environment", verdict: verdict, reason: reason, details: details)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : value
    }
}

extension AICLI {
    static func commandDoctor(_ invocation: Invocation, _ context: Context, _ out: Emitter) -> Int32 {
        AICLIDoctor.run(invocation, context, out)
    }
}
