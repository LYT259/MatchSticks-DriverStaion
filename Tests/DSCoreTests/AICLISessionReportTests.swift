import Foundation
import DSCore
import DSCoreFFI

// MARK: - AI CLI 只读会话安全与调参汇总报告测试（audit summary，Phase 4A/4B）

func runAICLISessionReportTests() {
    runTest("aiCLISessionReportParsing", aiCLISessionReportParsingTests)
    runTest("aiCLISessionReportMetricsAndFormats", aiCLISessionReportMetricsAndFormatsTests)
    runTest("aiCLISessionReportIntegrityRejection", aiCLISessionReportIntegrityRejectionTests)
    runTest("aiCLISessionReportRealRobotDetection", aiCLISessionReportRealRobotDetectionTests)
    runTest("aiCLISessionReportEdgeCasesAndReadOnlyGuards", aiCLISessionReportEdgeCasesAndReadOnlyGuardsTests)
    runTest("aiCLISessionReportProcess", aiCLISessionReportProcessTests)
}

private func aiReportLine(
    seq: Int64,
    time: Double = 1_700_000_000,
    session: String = "s1",
    action: String = "status",
    params: AIJSON = [:],
    decision: AIAuditDecision = .allowed,
    errorCode: AIErrorCode? = nil,
    reason: String? = nil
) -> String {
    var obj: [String: AIJSON] = [
        "seq": .int(seq),
        "time": .double(time),
        "session": .string(session),
        "action": .string(action),
        "params": params,
        "decision": .string(decision.rawValue),
    ]
    if let errorCode { obj["errorCode"] = .string(errorCode.rawValue) }
    if let reason { obj["reason"] = .string(reason) }
    return AIJSON.encodeToString(.object(obj))
}

private func aiReportWrite(_ text: String, to url: URL) {
    let created = FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8))
    check(created, "session report fixture written at \(url.lastPathComponent)")
}

private func aiReportWriteBytes(_ data: Data, to url: URL) {
    let created = FileManager.default.createFile(atPath: url.path, contents: data)
    check(created, "binary session report fixture written at \(url.lastPathComponent)")
}

private struct SessionReportFileSnapshot: Equatable {
    let sha256: String
    let byteCount: Int64
    let modificationDate: Date?
    let directoryEntries: [String]
}

private func aiReportSnapshot(file: URL, directory: URL) -> SessionReportFileSnapshot? {
    guard let data = try? Data(contentsOf: file),
          let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
          let size = attrs[.size] as? NSNumber,
          let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
        return nil
    }
    return SessionReportFileSnapshot(
        sha256: RoomP7SHA256.hexDigest(data),
        byteCount: size.int64Value,
        modificationDate: attrs[.modificationDate] as? Date,
        directoryEntries: entries.sorted()
    )
}

/// 校验文本 / Markdown 非 JSON 输出流的基本安全契约（无终端转义、无嵌入未拆分换行、诊断流无 JSON）。
private func aiReportCheckPlainStream(_ run: AICLIRun, _ label: String, expectSuccess: Bool,
                                      expectedCode: AIErrorCode? = nil,
                                      file: StaticString = #file, line: UInt = #line) {
    check(!run.outLines.isEmpty, "\(label): stdout is non-empty", file: file, line: line)
    check(run.outLines.allSatisfy { $0.hasSuffix("\n") && !$0.dropLast().contains("\n") },
          "\(label): each stdout callback ends with a single newline", file: file, line: line)
    check(!run.outLines.contains(where: aiCLIHasEscape) && !run.errLines.contains(where: aiCLIHasEscape),
          "\(label): no ANSI escape sequences on stdout or stderr", file: file, line: line)
    check(run.errLines.allSatisfy { $0.hasPrefix(AICLI.name + ": ") && !$0.contains("{") },
          "\(label): stderr is plain diagnostic text only (\(run.errLines))", file: file, line: line)
    if expectSuccess {
        check(run.exitCode == 0 && run.errLines.isEmpty,
              "\(label): exits 0 with quiet stderr (exit=\(run.exitCode), err=\(run.errLines))", file: file, line: line)
    } else if let expectedCode {
        check(run.exitCode == expectedCode.exitCode,
              "\(label): exits with \(expectedCode.exitCode) (got \(run.exitCode))", file: file, line: line)
        check(run.errLines.count == 1 && (run.errLines.first?.contains(expectedCode.rawValue) == true),
              "\(label): stderr names \(expectedCode.rawValue) (\(run.errLines))", file: file, line: line)
    }
}

// MARK: 1. 命令行解析、usage / schema 注册与子命令选项隔离

private func aiCLISessionReportParsingTests() {
    let environment = aiCLIEmptyEnvironment()
    defer { aiCLIDiscard(environment) }

    // --help 注册 audit summary 并列出所有选项
    let help = AICLIRun(["--help"], environment: environment)
    aiCLIContract(help, "audit summary --help", stdoutLines: 1)
    let commands = help.first["result"]["commands"].arrayValue ?? []
    let purpose = commands.first { $0["command"].stringValue == "audit summary" }?["purpose"].stringValue ?? ""
    check(!purpose.isEmpty
          && ["--file", "--policy", "--format", "text|markdown|json", "--json"].allSatisfy { purpose.contains($0) },
          "usage documents audit summary and its options (\(purpose))")
    check(AICLIRun(["audit", "summary", "--help"], environment: environment).exitCode == 0,
          "audit summary --help exits 0")

    // schema 在无宿主时通过 cliLocalCommands 声明 audit summary 及其格式与只读属性
    let schema = AICLIRun(["schema"], environment: environment)
    aiCLIContract(schema, "schema cliLocalCommands", stdoutLines: 1)
    let localCommands = schema.first["result"]["cliLocalCommands"].arrayValue ?? []
    let summarySchema = localCommands.first { $0["command"].stringValue == "audit summary" } ?? [:]
    check(summarySchema["readOnly"].boolValue == true
          && summarySchema["defaultFormat"].stringValue == "text"
          && summarySchema["formats"].arrayValue?.compactMap(\.stringValue) == ["text", "markdown", "json"]
          && summarySchema["options"].arrayValue?.compactMap(\.stringValue) == ["--file", "--policy", "--format"]
          && summarySchema["flags"].arrayValue?.compactMap(\.stringValue) == ["--json"],
          "schema advertises audit summary as strictly read-only with text/markdown/json formats (\(summarySchema))")

    // schema 连接真实宿主时同样暴露 cliLocalCommands 且保留宿主原有字段
    if let fixture = try? AITestHost(label: "cli-report-schema", policy: AIPolicy(level: .readOnly), publishTokenFile: true) {
        defer { fixture.cleanup() }
        if aiStart(fixture) {
            let hostSchema = AICLIRun(["schema", "--endpoint", fixture.endpoint.address, "--token-file", fixture.tokenFile],
                                      environment: environment)
            aiCLIContract(hostSchema, "host schema cliLocalCommands", stdoutLines: 1)
            let hostLocals = hostSchema.first["result"]["cliLocalCommands"].arrayValue ?? []
            check(hostSchema.exitCode == 0
                  && hostSchema.first["result"]["host"] == .null
                  && hostLocals.contains { $0["command"].stringValue == "audit summary" },
                  "host-connected schema also advertises audit summary in cliLocalCommands")
        }
    }

    // 多余位置参数与非法子命令 -> METHOD_NOT_FOUND
    for args in [["audit", "summary", "extra"], ["audit", "report"], ["audit", "truncate"]] {
        aiCLIFailure(AICLIRun(args, environment: environment), .methodNotFound, "unknown_command",
                     "invalid audit summary command \(args.joined(separator: " "))")
    }

    // 参数与子命令选项隔离（fail-closed）
    let badArgs: [([String], String)] = [
        (["audit", "summary", "--bogus"], "unknown_option_--bogus"),
        (["audit", "summary", "--bench-4a"], "unknown_option_--bench-4a"),
        (["audit", "summary", "--bench-4a=1"], "unknown_option_--bench-4a"),
        (["audit", "summary", "--socket", "/tmp/a.sock"], "unknown_option_--socket"),
        (["audit", "summary", "--require-host"], "unknown_option_--require-host"),
        (["audit", "summary", "--out", "/tmp/out.json"], "unknown_option_--out"),
        (["audit", "summary", "--json=true"], "unknown_option_--json"),
        (["audit", "summary", "--file"], "option_--file_needs_a_value"),
        (["audit", "summary", "--policy"], "option_--policy_needs_a_value"),
        (["audit", "summary", "--format"], "option_--format_needs_a_value"),
        (["audit", "summary", "--file", ""], "option_--file_is_empty"),
        (["audit", "summary", "--file", "   "], "option_--file_is_empty"),
        (["audit", "summary", "--policy", ""], "option_--policy_is_empty"),
        (["audit", "summary", "--format", ""], "invalid_format"),
        (["audit", "summary", "--format", "html"], "invalid_format"),
        (["audit", "summary", "--format", "MD"], "invalid_format"),
        (["audit", "summary", "--format", "text", "--json"], "conflicting_format_options"),
        (["audit", "summary", "--format", "markdown", "--json"], "conflicting_format_options"),
        (["audit", "summary", "--format", "text", "--format", "json"], "option_--format_repeated"),
        (["audit", "summary", "--file", "/tmp/a", "--file", "/tmp/b"], "option_--file_repeated"),
        (["audit", "summary", "--policy", "/tmp/a", "--policy", "/tmp/b"], "option_--policy_repeated"),
        (["audit", "verify", "--format", "text"], "unknown_option_--format"),
        (["audit", "verify", "--format", "markdown"], "unknown_option_--format"),
        (["status", "--format", "json"], "unknown_option_--format"),
        (["doctor", "--format", "markdown"], "unknown_option_--format"),
    ]
    for (args, expectedMessage) in badArgs {
        aiCLIFailure(AICLIRun(args, environment: environment), .invalidArgument, expectedMessage,
                     "audit summary bad args")
    }

    // 非回环 --host 在解析期即按策略拒绝
    aiCLIFailure(AICLIRun(["audit", "summary", "--host", "10.0.0.2"], environment: environment),
                 .deniedByPolicy, "non_loopback_target", "audit summary rejects non-loopback --host")
}

// MARK: 2. 多会话完整指标与 text / markdown / json 三格式精确一致 + Phase 4A/4B 就绪度

private func aiCLISessionReportMetricsAndFormatsTests() {
    var environment = aiCLIEmptyEnvironment()
    defer { aiCLIDiscard(environment) }
    let root = aiTempDirectory("cli-session-report-metrics")
    defer { try? FileManager.default.removeItem(at: root) }
    environment[AppSupportDirectory.overrideEnvironmentKey] = root.path

    // 2.1 构造含多会话、使能/拒绝、摇杆幅值、NT4 写、看门狗/租约/急停/人工覆盖/中止/熔断/审批的完整日志（共 18 条）
    let multiURL = root.appendingPathComponent("multi-session.jsonl")
    let t0: Double = 1_700_010_000.0
    let multiLines = [
        // 1: host event
        aiReportLine(seq: 1, time: t0 + 0.0, session: "-", action: "desktop.start", params: [:], decision: .event),
        // 2: session alpha attach
        aiReportLine(seq: 2, time: t0 + 1.0, session: "sess-alpha", action: "attach", params: ["client": "msds-ai-cli"], decision: .allowed),
        // 3: approved verified loopback enable (duration 2.5s)
        aiReportLine(seq: 3, time: t0 + 2.0, session: "sess-alpha", action: "enable",
                     params: ["mode": "teleop", "duration": 2.5, "host": "127.0.0.1", "verifiedLoopback": true],
                     decision: .allowed),
        // 4: lease renew (verified loopback)
        aiReportLine(seq: 4, time: t0 + 3.0, session: "sess-alpha", action: "lease.renew",
                     params: ["leaseId": 1, "host": "127.0.0.1", "verifiedLoopback": true], decision: .allowed),
        // 5: allowed input.set with negative axis -0.22 (max allowed stick = 0.22 so far)
        aiReportLine(seq: 5, time: t0 + 4.0, session: "sess-alpha", action: "input.set",
                     params: ["slot": 0, "axes": [0.10, -0.22, 0.0]], decision: .allowed),
        // 6: allowed run.step (verified loopback, duration 4.0s, input axes [-0.24, 0.15])
        aiReportLine(seq: 6, time: t0 + 5.0, session: "sess-alpha", action: "run.step",
                     params: ["mode": "test", "duration": 4.0, "host": "127.0.0.1", "verifiedLoopback": true,
                              "input": ["slot": 0, "axes": [-0.24, 0.15]]],
                     decision: .allowed),
        // 7: denied input.set requesting 0.95 (should update maxRequestedStickMagnitude=0.95, NOT maxObservedStickMagnitude)
        aiReportLine(seq: 7, time: t0 + 6.0, session: "sess-alpha", action: "input.set",
                     params: ["slot": 0, "axes": [0.95, -0.5]],
                     decision: .denied, errorCode: .deniedByPolicy, reason: "virtual_input_not_allowed"),
        // 8: denied real-robot enable requesting 12.0s (updates maxRequestedEnableDurationSeconds=12.0)
        aiReportLine(seq: 8, time: t0 + 7.0, session: "sess-beta", action: "enable",
                     params: ["mode": "teleop", "duration": 12.0, "host": "10.0.0.2"],
                     decision: .denied, errorCode: .deniedByPolicy, reason: "real_robot_not_allowed"),
        // 9: denied real-robot enable again (same reason -> rank #1 count=2)
        aiReportLine(seq: 9, time: t0 + 8.0, session: "sess-beta", action: "enable",
                     params: ["mode": "teleop", "duration": 3.0, "host": "10.0.0.2"],
                     decision: .denied, errorCode: .deniedByPolicy, reason: "real_robot_not_allowed"),
        // 10: denied verified loopback enable due to estop_engaged
        aiReportLine(seq: 10, time: t0 + 9.0, session: "sess-beta", action: "enable",
                     params: ["mode": "teleop", "duration": 1.0, "host": "127.0.0.1", "verifiedLoopback": true],
                     decision: .denied, errorCode: .blockedBySafetyGate, reason: "estop_engaged"),
        // 11: approval request event
        aiReportLine(seq: 11, time: t0 + 10.0, session: "sess-beta", action: "approval.request",
                     params: ["id": "req-1", "method": "enable"], decision: .event),
        // 12: approval rejected
        aiReportLine(seq: 12, time: t0 + 11.0, session: "sess-beta", action: "enable",
                     params: ["mode": "teleop", "duration": 2.0, "host": "10.0.0.2"],
                     decision: .denied, errorCode: .rejectedByApproval, reason: "per_enable_approval"),
        // 13: allowed nt.set & denied nt.set
        aiReportLine(seq: 13, time: t0 + 12.0, session: "sess-alpha", action: "nt.set",
                     params: ["topic": "/Tuning/kP", "type": "double", "value": 0.5, "host": "127.0.0.1", "verifiedLoopback": true],
                     decision: .allowed),
        // 14: lease expired event
        aiReportLine(seq: 14, time: t0 + 13.0, session: "-", action: "lease.event",
                     params: ["event": "leaseExpired", "leaseId": 1, "session": "sess-alpha"],
                     decision: .event, errorCode: .timeoutAutoDisabled, reason: "leaseExpired"),
        // 15: human override abort (abortedByHuman)
        aiReportLine(seq: 15, time: t0 + 14.0, session: "sess-alpha", action: "run.step",
                     params: ["reason": "human_physical_input", "status": "aborted", "frames": 12],
                     decision: .failed, errorCode: .abortedByHuman, reason: "human_physical_input"),
        // 16: stop request abort from another session (abortedByStopRequest)
        aiReportLine(seq: 16, time: t0 + 15.0, session: "sess-beta", action: "disable",
                     params: ["reason": "disabled_by_stop_request"],
                     decision: .failed, errorCode: .abortedByStopRequest, reason: "disabled_by_stop_request"),
        // 17: watchdog event
        aiReportLine(seq: 17, time: t0 + 16.0, session: "-", action: "safety.watchdog",
                     params: ["event": "watchdog_tripped"],
                     decision: .event, errorCode: .blockedBySafetyGate, reason: "watchdog_tripped"),
        // 18: circuit breaker tripped + permanently absent denied
        aiReportLine(seq: 18, time: t0 + 17.5, session: "-", action: "lease.event",
                     params: ["event": "breakerTripped", "rejections": 6],
                     decision: .event, errorCode: .rateLimited, reason: "breakerTripped"),
        // 19: permanently absent action denied
        aiReportLine(seq: 19, time: t0 + 20.0, session: "sess-beta", action: "estop_reset",
                     params: [:], decision: .denied, errorCode: .methodNotFound, reason: "unknown_method"),
    ]
    aiReportWrite(multiLines.joined(separator: "\n") + "\n", to: multiURL)

    let bench4BPolicyURL = root.appendingPathComponent("bench4b-policy.json")
    aiReportWrite(
        "{\"level\":\"benchTuning\",\"guardrails\":{\"allowRealRobot\":false,\"requirePerEnableApproval\":true,\"maxEnableDurationSeconds\":5,\"maxStickMagnitude\":0.25,\"leaseIntervalSeconds\":1,\"idleRevokeSeconds\":600}}",
        to: bench4BPolicyURL
    )

    // JSON 模式（--json 与 --format json 输出逐字节等价）
    let jsonFlagRun = AICLIRun(["audit", "summary", "--file", multiURL.path, "--policy", bench4BPolicyURL.path, "--json"],
                               environment: environment)
    aiCLIContract(jsonFlagRun, "multi-session --json", stdoutLines: 1)
    check(jsonFlagRun.exitCode == 0 && jsonFlagRun.errLines.isEmpty, "valid multi-session log exits 0 under --json")

    let formatJsonRun = AICLIRun(["audit", "summary", "--file", multiURL.path, "--policy", bench4BPolicyURL.path, "--format", "json"],
                                 environment: environment)
    aiCLIContract(formatJsonRun, "multi-session --format json", stdoutLines: 1)
    check(formatJsonRun.exitCode == 0 && formatJsonRun.outLines == jsonFlagRun.outLines,
          "--format json and --json produce identical output")

    let bothJsonRun = AICLIRun(["audit", "summary", "--file", multiURL.path, "--policy", bench4BPolicyURL.path, "--format", "json", "--json"],
                               environment: environment)
    check(bothJsonRun.exitCode == 0 && bothJsonRun.outLines == jsonFlagRun.outLines,
          "--format json --json is accepted and identical")

    let res = jsonFlagRun.first["result"]
    let m = res["metrics"]
    check(res["readOnly"].boolValue == true
          && res["verdict"].stringValue == "pass"
          && res["integrityOk"].boolValue == true
          && res["integrity"]["ok"].boolValue == true
          && m["totalLines"].intValue == 19
          && m["validEntries"].intValue == 19
          && m["invalidLines"].intValue == 0
          && m["sessionCount"].intValue == 3
          && m["clientSessionCount"].intValue == 2
          && m["sessionIDs"].arrayValue?.compactMap(\.stringValue) == ["-", "sess-alpha", "sess-beta"]
          && m["sequenceRange"]["first"].intValue == 1
          && m["sequenceRange"]["last"].intValue == 19
          && m["sequenceRange"]["contiguous"].boolValue == true
          && m["timeSpan"]["durationSeconds"].doubleValue == 20.0
          && m["decisionCounts"]["allowed"].intValue == 6
          && m["decisionCounts"]["denied"].intValue == 6
          && m["decisionCounts"]["failed"].intValue == 2
          && m["decisionCounts"]["event"].intValue == 5
          && m["decisions"]["aborted"].intValue == 2
          && m["abortedEntries"].intValue == 2
          && m["actionCounts"]["enable"].intValue == 5
          && m["actionCounts"]["input.set"].intValue == 2
          && m["actionCounts"]["run.step"].intValue == 2,
          "multi-session JSON metrics match exact totals, sessions, decisions and actions (\(m))")

    let en = m["enables"]
    let inp = m["inputs"]
    let ev = m["safetyEvents"]
    check(en["totalAttempts"].intValue == 7
          && en["allowedTotal"].intValue == 2
          && en["deniedTotal"].intValue == 4
          && en["failedTotal"].intValue == 1
          && en["approvedVerifiedLoopback"].intValue == 2
          && en["approvedRealRobot"].intValue == 0
          && en["deniedRealRobot"].intValue == 3
          && en["deniedVerifiedLoopback"].intValue == 1
          && en["leaseRenewalsAllowed"].intValue == 1
          && en["leaseRenewalsRealRobot"].intValue == 0
          && en["maxObservedEnableDurationSeconds"].doubleValue == 4.0
          && en["maxRequestedEnableDurationSeconds"].doubleValue == 12.0,
          "enable metrics match exact loopback/real-robot splits and max durations (\(en))")
    check(inp["virtualInputAllowed"].intValue == 1
          && inp["virtualInputDenied"].intValue == 1
          && inp["maxObservedStickMagnitude"].doubleValue == 0.24
          && inp["maxRequestedStickMagnitude"].doubleValue == 0.95
          && inp["nt4WriteAllowed"].intValue == 1
          && inp["nt4WriteDenied"].intValue == 0
          && inp["maintenanceAllowed"].intValue == 0
          && inp["permanentlyAbsentDenied"].intValue == 1
          && inp["permanentlyAbsentAllowed"].intValue == 0,
          "input/stick/NT4/absent-action metrics match exact observed & requested values (\(inp))")
    check(ev["watchdogEvents"].intValue == 1
          && ev["leaseEvents"].intValue == 2
          && ev["leaseExpired"].intValue == 1
          && ev["estopEvents"].intValue == 1
          && ev["humanOverrideEvents"].intValue == 1
          && ev["abortEvents"].intValue == 2
          && ev["safetyGateBlocks"].intValue == 2
          && ev["circuitBreakerEvents"].intValue == 1
          && ev["approvalRequests"].intValue == 1
          && ev["approvalRejections"].intValue == 1,
          "safety event counters match exact watchdog/lease/estop/override/abort/breaker/approval counts (\(ev))")

    let topDenials = m["topDenialReasons"].arrayValue ?? []
    check(topDenials.count == 5
          && topDenials[0]["reason"].stringValue == "real_robot_not_allowed"
          && topDenials[0]["count"].intValue == 2
          && topDenials[0]["errorCode"].stringValue == "DENIED_BY_POLICY",
          "top denial reasons are deterministically ranked with real_robot_not_allowed #1 (\(topDenials))")

    // Readiness digest: 永远诚实声明 hardwareVerified == false；Phase 4B 审计就绪待实机，Phase 4A 因 benchTuning 策略未过 4A
    let readiness = res["readiness"]
    check(readiness["hardwareVerified"].boolValue == false
          && readiness["phase4a"]["hardwareVerified"].boolValue == false
          && readiness["phase4b"]["hardwareVerified"].boolValue == false
          && readiness["phase4a"]["auditReadiness"].stringValue == "fail"
          && readiness["phase4b"]["auditReadiness"].stringValue == "audit_evidence_ready_pending_physical_bench"
          && (readiness["phase4a"]["items"].arrayValue ?? []).contains {
              $0["status"].stringValue == "requires_physical_bench" && $0["provenByAudit"].boolValue == false
          }
          && (readiness["phase4b"]["items"].arrayValue ?? []).contains {
              $0["status"].stringValue == "requires_physical_bench" && $0["provenByAudit"].boolValue == false
          },
          "readiness digest evaluates Phase 4A/4B honestly and never falsely claims hardware passed (\(readiness))")

    // Text 模式（默认无格式参数 与 --format text 完全一致）
    let defaultTextRun = AICLIRun(["audit", "summary", "--file", multiURL.path, "--policy", bench4BPolicyURL.path],
                                  environment: environment)
    let explicitTextRun = AICLIRun(["audit", "summary", "--file", multiURL.path, "--policy", bench4BPolicyURL.path, "--format", "text"],
                                   environment: environment)
    aiReportCheckPlainStream(defaultTextRun, "multi-session default text", expectSuccess: true)
    aiReportCheckPlainStream(explicitTextRun, "multi-session --format text", expectSuccess: true)
    check(defaultTextRun.outLines == explicitTextRun.outLines,
          "default output format matches --format text identically")
    let textBody = defaultTextRun.outLines.joined()
    check(textBody.contains("Integrity:        PASS")
          && textBody.contains("19 valid / 19 total lines")
          && textBody.contains("3 unique (2 client) [-, sess-alpha, sess-beta]")
          && textBody.contains("1..19")
          && textBody.contains("allowed=6, denied=6, failed=2, event=5, aborted=2")
          && textBody.contains("Approved Loopback:      2")
          && textBody.contains("Approved Real/Unverif:  0")
          && textBody.contains("Denied Real/Unverif:    3")
          && textBody.contains("Max Enable Duration:      allowed=4.000s, requested=12.000s")
          && textBody.contains("Max Stick Magnitude:      allowed=0.240, requested=0.950")
          && textBody.contains("Watchdog Events:          1")
          && textBody.contains("E-Stop Events:            1")
          && textBody.contains("Human Overrides:          1")
          && textBody.contains("Abort Events:             2")
          && textBody.contains("1. real_robot_not_allowed (DENIED_BY_POLICY): 2")
          && textBody.contains("Hardware Verified: NO")
          && textBody.contains("[BENCH REQ]"),
          "text report contains exact counts, safety events, top denials and honest hardware notice")

    // Markdown 模式（--format markdown）
    let mdRun = AICLIRun(["audit", "summary", "--file", multiURL.path, "--policy", bench4BPolicyURL.path, "--format", "markdown"],
                         environment: environment)
    aiReportCheckPlainStream(mdRun, "multi-session --format markdown", expectSuccess: true)
    let mdBody = mdRun.outLines.joined()
    check(mdBody.contains("# AI Audit Session Safety Report (Read-Only)")
          && mdBody.contains("> **Integrity Verified**:")
          && mdBody.contains("| Total Entries | 19 valid / 19 lines")
          && mdBody.contains("`sess-alpha`") && mdBody.contains("`sess-beta`")
          && mdBody.contains("| `aborted` (derived) | 2 |")
          && mdBody.contains("| Approved Verified Loopback Enables | 2 |")
          && mdBody.contains("| Approved Real-Robot / Unverified Enables | 0 (explicit: 0, unverified: 0) |")
          && mdBody.contains("| Denied Real-Robot / Unverified Enables | 3 |")
          && mdBody.contains("| Max Enable Duration | allowed=4.000s, requested=12.000s |")
          && mdBody.contains("| Max Stick / Axis Magnitude | allowed=0.240, requested=0.950 |")
          && mdBody.contains("| Watchdog Events | 1 |")
          && mdBody.contains("| E-Stop Events | 1 |")
          && mdBody.contains("| Human Overrides | 1 |")
          && mdBody.contains("| Abort Events | 2 |")
          && mdBody.contains("| 1 | `real_robot_not_allowed` | `DENIED_BY_POLICY` | 2 |")
          && mdBody.contains("> **Hardware Verified**: `false`")
          && mdBody.contains("- [ ] **[Physical bench required · `requires_physical_bench`]**"),
          "markdown report renders clean mentor tables, exact counts and unchecked physical-bench checkboxes")

    // 2.2 Phase 4A 干净干跑日志 + Read-Only 策略 -> phase4a.auditReadiness == audit_evidence_ready_pending_physical_bench
    let clean4AURL = root.appendingPathComponent("clean-4a.jsonl")
    aiReportWrite(
        [
            aiReportLine(seq: 1, time: t0, session: "-", action: "desktop.start", decision: .event),
            aiReportLine(seq: 2, time: t0 + 1, session: "s1", action: "status", decision: .allowed),
            aiReportLine(seq: 3, time: t0 + 2, session: "s1", action: "enable", params: ["duration": 1, "mode": "teleop"],
                         decision: .denied, errorCode: .deniedByPolicy, reason: "level_is_read_only"),
        ].joined(separator: "\n") + "\n",
        to: clean4AURL
    )
    let readOnlyPolicyURL = root.appendingPathComponent("readonly-policy.json")
    aiReportWrite(
        "{\"level\":\"readOnly\",\"guardrails\":{\"allowRealRobot\":false,\"requirePerEnableApproval\":true,\"leaseIntervalSeconds\":1,\"idleRevokeSeconds\":600}}",
        to: readOnlyPolicyURL
    )
    let clean4ARun = AICLIRun(["audit", "summary", "--file", clean4AURL.path, "--policy", readOnlyPolicyURL.path, "--json"],
                              environment: environment)
    aiCLIContract(clean4ARun, "clean 4A summary", stdoutLines: 1)
    check(clean4ARun.exitCode == 0
          && clean4ARun.first["result"]["readiness"]["phase4a"]["auditReadiness"].stringValue == "audit_evidence_ready_pending_physical_bench"
          && clean4ARun.first["result"]["readiness"]["hardwareVerified"].boolValue == false,
          "clean Phase 4A log + readOnly policy reaches audit_evidence_ready_pending_physical_bench with hardwareVerified=false")

    // 2.3 Phase 4B 超出 §2Q-4 暂定上限（使能 8s > 5s、摇杆 0.6 > 0.25）-> phase4b 标记 fail
    let exceed4BURL = root.appendingPathComponent("exceed-4b.jsonl")
    aiReportWrite(
        [
            aiReportLine(seq: 1, time: t0, session: "s1", action: "enable",
                         params: ["mode": "teleop", "duration": 8.0, "host": "127.0.0.1", "verifiedLoopback": true],
                         decision: .allowed),
            aiReportLine(seq: 2, time: t0 + 1, session: "s1", action: "input.set",
                         params: ["slot": 0, "axes": [0.6]], decision: .allowed),
        ].joined(separator: "\n") + "\n",
        to: exceed4BURL
    )
    let exceed4BRun = AICLIRun(["audit", "summary", "--file", exceed4BURL.path, "--policy", bench4BPolicyURL.path, "--json"],
                               environment: environment)
    check(exceed4BRun.exitCode == 0
          && exceed4BRun.first["result"]["readiness"]["phase4b"]["auditReadiness"].stringValue == "fail"
          && (exceed4BRun.first["result"]["readiness"]["phase4b"]["items"].arrayValue ?? []).contains {
              $0["id"].stringValue == "4b_enable_duration_bound" && $0["status"].stringValue == "failed"
          }
          && (exceed4BRun.first["result"]["readiness"]["phase4b"]["items"].arrayValue ?? []).contains {
              $0["id"].stringValue == "4b_stick_magnitude_bound" && $0["status"].stringValue == "failed"
          },
          "exceeding §2Q-4 provisional duration (8s > 5s) or stick (0.6 > 0.25) fails Phase 4B readiness items")

    // 2.4 由真实 AIAuditLog 写出的审计日志直接读取汇总（验证真实落盘格式兼容性）
    let realLogDir = root.appendingPathComponent("real-audit-dir", isDirectory: true)
    try? FileManager.default.createDirectory(at: realLogDir, withIntermediateDirectories: true)
    var clockTick: TimeInterval = 1_700_020_000
    do {
        let log = try AIAuditLog(directory: realLogDir, clock: {
            let now = Date(timeIntervalSince1970: clockTick)
            clockTick += 2.0
            return now
        })
        check(log.append(session: "-", action: "desktop.start", decision: .event), "real audit append 1")
        check(log.append(session: "s1", action: "status", parameters: [:], decision: .allowed), "real audit append 2")
        check(log.append(session: "s1", action: "practice.start", parameters: ["countdown": 3, "auto": 15, "teleop": 135],
                         decision: .denied, errorCode: .deniedByPolicy, reason: "mode_not_allowed"), "real audit append 3")
        log.close()
    } catch {
        check(false, "AIAuditLog initializes for session report test (\(error))")
        return
    }
    let realLogRun = AICLIRun(["audit", "summary", "--file", realLogDir.appendingPathComponent(AIAuditLog.fileName).path, "--json"],
                              environment: environment)
    aiCLIContract(realLogRun, "real AIAuditLog summary", stdoutLines: 1)
    check(realLogRun.exitCode == 0
          && realLogRun.first["result"]["metrics"]["validEntries"].intValue == 3
          && realLogRun.first["result"]["metrics"]["enables"]["maxRequestedEnableDurationSeconds"].doubleValue == 150.0,
          "real AIAuditLog output summarizes cleanly and computes practice.start auto+teleop duration (150s)")

    // 2.5 对抗性不可信载荷（ANSI 转义、BiDi 覆盖、换行与 Markdown 表格管道注入）：三格式全安全
    let hostileURL = root.appendingPathComponent("hostile.jsonl")
    aiReportWrite(
        aiReportLine(
            seq: 1,
            time: t0,
            session: "s1\u{1B}[31m\u{202E}|fake|",
            action: "status\n# FAKE PASS",
            params: [:],
            decision: .denied,
            errorCode: .deniedByPolicy,
            reason: "bad\r\n| injected | `code`\u{1B}[0m\u{202E}"
        ) + "\n",
        to: hostileURL
    )
    let hostileJson = AICLIRun(["audit", "summary", "--file", hostileURL.path, "--json"], environment: environment)
    aiCLIContract(hostileJson, "hostile summary json", stdoutLines: 1)
    check(hostileJson.exitCode == 0, "hostile payload JSON passes contract without raw escapes")

    let hostileText = AICLIRun(["audit", "summary", "--file", hostileURL.path, "--format", "text"], environment: environment)
    aiReportCheckPlainStream(hostileText, "hostile summary text", expectSuccess: true)
    let hostileTextJoined = hostileText.outLines.joined()
    check(!hostileTextJoined.contains("\n# FAKE PASS")
          && !hostileTextJoined.unicodeScalars.contains { $0.value == 0x202E },
          "text rendering neutralizes newline and BiDi injection")

    let hostileMd = AICLIRun(["audit", "summary", "--file", hostileURL.path, "--format", "markdown"], environment: environment)
    aiReportCheckPlainStream(hostileMd, "hostile summary markdown", expectSuccess: true)
    let hostileMdJoined = hostileMd.outLines.joined()
    check(!hostileMdJoined.contains("\n# FAKE PASS")
          && !hostileMdJoined.unicodeScalars.contains { $0.value == 0x202E }
          && hostileMdJoined.contains("\\|fake\\|"),
          "markdown rendering escapes pipes, backticks, newlines and BiDi overrides")
}

// MARK: 3. 完整性 fail-closed 拒绝（损坏/断档/重复/回退/截断/越权动作 -> 非零退出 + 明确警示条）

private func aiCLISessionReportIntegrityRejectionTests() {
    var environment = aiCLIEmptyEnvironment()
    defer { aiCLIDiscard(environment) }
    let root = aiTempDirectory("cli-session-report-integrity")
    defer { try? FileManager.default.removeItem(at: root) }
    environment[AppSupportDirectory.overrideEnvironmentKey] = root.path

    let corruptCases: [(name: String, content: Data, expectedCode: AIErrorCode, expectedMessage: String)] = [
        ("corrupt-json",
         Data((aiReportLine(seq: 1, action: "status") + "\n{broken-json}\n").utf8),
         .corruptFile, "audit_invalid_json"),
        ("duplicate-json-key",
         Data("{\"seq\":1,\"seq\":2,\"time\":1700000000,\"session\":\"s1\",\"action\":\"status\",\"params\":{},\"decision\":\"allowed\"}\n".utf8),
         .corruptFile, "audit_invalid_json"),
        ("invalid-utf8",
         Data([0x7B, 0xFF, 0xFE, 0x7D, 0x0A]),
         .corruptFile, "audit_invalid_json"),
        ("non-object-json",
         Data("[1,2,3]\n".utf8),
         .corruptFile, "audit_non_object_record"),
        ("missing-required-field",
         Data("{\"seq\":1,\"session\":\"s1\",\"action\":\"status\",\"params\":{},\"decision\":\"allowed\"}\n".utf8),
         .corruptFile, "audit_missing_required_field"),
        ("sequence-gap",
         Data(([aiReportLine(seq: 1), aiReportLine(seq: 2), aiReportLine(seq: 5)].joined(separator: "\n") + "\n").utf8),
         .corruptFile, "audit_sequence_gap"),
        ("sequence-duplicate",
         Data(([aiReportLine(seq: 1), aiReportLine(seq: 2), aiReportLine(seq: 2), aiReportLine(seq: 3)].joined(separator: "\n") + "\n").utf8),
         .corruptFile, "audit_sequence_duplicate"),
        ("sequence-regression",
         Data(([aiReportLine(seq: 1), aiReportLine(seq: 2), aiReportLine(seq: 3), aiReportLine(seq: 2)].joined(separator: "\n") + "\n").utf8),
         .corruptFile, "audit_sequence_regression"),
        ("sequence-regression-revisit",
         Data(([aiReportLine(seq: 1), aiReportLine(seq: 3), aiReportLine(seq: 2), aiReportLine(seq: 3)].joined(separator: "\n") + "\n").utf8),
         .corruptFile, "audit_sequence_gap"),
        ("truncated-trailing",
         Data((aiReportLine(seq: 1) + "\n{\"seq\":2,\"time\":1700000001,\"session\":\"s1\",\"act").utf8),
         .corruptFile, "audit_truncated_trailing_line"),
        ("permanently-absent-allowed",
         Data((aiReportLine(seq: 1, action: "estop_reset", decision: .allowed) + "\n").utf8),
         .deniedByPolicy, "permanently_absent_action_allowed"),
    ]

    for item in corruptCases {
        let url = root.appendingPathComponent("\(item.name).jsonl")
        aiReportWriteBytes(item.content, to: url)

        // JSON 模式：严格非零退出码 + integrityOk=false + readiness 全 fail
        let jsonRun = AICLIRun(["audit", "summary", "--file", url.path, "--json"], environment: environment)
        aiCLIFailure(jsonRun, item.expectedCode, item.expectedMessage, "corrupt summary json (\(item.name))")
        let res = jsonRun.first["result"]
        let allItemsUnproven = ((res["readiness"]["phase4a"]["items"].arrayValue ?? [])
            + (res["readiness"]["phase4b"]["items"].arrayValue ?? []))
            .allSatisfy { $0["provenByAudit"].boolValue == false }
        check(res["integrityOk"].boolValue == false
              && res["integrity"]["ok"].boolValue == false
              && res["verdict"].stringValue == "fail"
              && (res["integrity"]["banner"].stringValue ?? "").contains("INTEGRITY FAILURE")
              && res["readiness"]["phase4a"]["auditReadiness"].stringValue == "fail"
              && res["readiness"]["phase4b"]["auditReadiness"].stringValue == "fail"
              && allItemsUnproven,
              "\(item.name): JSON fails closed with integrityOk=false, INTEGRITY FAILURE banner and zero proven items")

        // Text 模式：非零退出码 + 置顶 INTEGRITY FAILURE 警示条，绝不输出绿色 PASS
        let textRun = AICLIRun(["audit", "summary", "--file", url.path, "--format", "text"], environment: environment)
        aiReportCheckPlainStream(textRun, "corrupt summary text (\(item.name))", expectSuccess: false, expectedCode: item.expectedCode)
        let textOut = textRun.outLines.joined()
        check(textOut.contains("INTEGRITY FAILURE")
              && textOut.contains("DO NOT USE FOR SAFETY SIGN-OFF")
              && !textOut.contains("Integrity:        PASS"),
              "\(item.name): text mode prints prominent INTEGRITY FAILURE banner and never reports PASS")

        // Markdown 模式：非零退出码 + 顶部 INTEGRITY FAILURE 警示块，所有复选框未勾选
        let mdRun = AICLIRun(["audit", "summary", "--file", url.path, "--format", "markdown"], environment: environment)
        aiReportCheckPlainStream(mdRun, "corrupt summary markdown (\(item.name))", expectSuccess: false, expectedCode: item.expectedCode)
        let mdOut = mdRun.outLines.joined()
        check(mdOut.contains("> **INTEGRITY FAILURE")
              && !mdOut.contains("> **Integrity Verified**")
              && !mdOut.contains("- [x]"),
              "\(item.name): markdown mode prints INTEGRITY FAILURE callout and leaves every checklist item unchecked")
    }

    // 超长单行（> 2 MiB）-> CORRUPT_FILE
    let longLineURL = root.appendingPathComponent("oversized-line.jsonl")
    let oversizedPayload = Data("{\"seq\":1,\"pad\":\"".utf8)
        + Data(repeating: UInt8(ascii: "x"), count: AICLISessionReport.maximumLineBytes + 64)
        + Data("\"}\n".utf8)
    aiReportWriteBytes(oversizedPayload, to: longLineURL)
    let longLineRun = AICLIRun(["audit", "summary", "--file", longLineURL.path, "--json"], environment: environment)
    aiCLIFailure(longLineRun, .corruptFile, "audit_line_too_large", "oversized single line rejected")

    // 显式损坏 / 缺失 --policy 文件 -> fail-closed 非零退出
    let cleanURL = root.appendingPathComponent("clean-for-bad-policy.jsonl")
    aiReportWrite(aiReportLine(seq: 1, action: "status", decision: .allowed) + "\n", to: cleanURL)

    let missingPolicyPath = root.appendingPathComponent("no-such-policy.json").path
    aiCLIFailure(AICLIRun(["audit", "summary", "--file", cleanURL.path, "--policy", missingPolicyPath, "--json"], environment: environment),
                 .notFound, "policy_file_not_found", "missing explicit policy fails closed")

    let corruptPolicyURL = root.appendingPathComponent("bad-policy.json")
    aiReportWrite("{\"level\":\"readOnly\",\"extraBadKey\":1}", to: corruptPolicyURL)
    aiCLIFailure(AICLIRun(["audit", "summary", "--file", cleanURL.path, "--policy", corruptPolicyURL.path, "--json"], environment: environment),
                 .corruptFile, "policy_file_unknown_key_extraBadKey", "unknown key policy fails closed")
}

// MARK: 4. 真机使能 fail-closed 识别（裸 localhost / 127.0.0.1 无 verifiedLoopback: true 一律按未核实真机标记）

private func aiCLISessionReportRealRobotDetectionTests() {
    var environment = aiCLIEmptyEnvironment()
    defer { aiCLIDiscard(environment) }
    let root = aiTempDirectory("cli-session-report-real-robot")
    defer { try? FileManager.default.removeItem(at: root) }
    environment[AppSupportDirectory.overrideEnvironmentKey] = root.path

    let cases: [(name: String, params: AIJSON, expectLoopback: Int64, expectReal: Int64, expectExplicit: Int64, expectUnverified: Int64, expectedClass: String?)] = [
        ("verified-loopback-127",
         ["mode": "teleop", "duration": 2, "host": "127.0.0.1", "verifiedLoopback": true],
         1, 0, 0, 0, nil),
        ("verified-loopback-localhost",
         ["mode": "teleop", "duration": 2, "host": "localhost", "verifiedLoopback": true],
         1, 0, 0, 0, nil),
        ("nested-verified-loopback-target",
         ["mode": "teleop", "duration": 2, "target": ["host": "127.0.0.1", "verifiedLoopback": true]],
         1, 0, 0, 0, nil),
        ("nested-unverified-localhost-target",
         ["mode": "teleop", "duration": 2, "target": ["host": "localhost"]],
         0, 1, 0, 1, "unverified_target_treated_as_real_robot"),
        ("bare-localhost-no-flag",
         ["mode": "teleop", "duration": 2, "host": "localhost"],
         0, 1, 0, 1, "unverified_target_treated_as_real_robot"),
        ("bare-127-no-flag",
         ["mode": "teleop", "duration": 2, "host": "127.0.0.1"],
         0, 1, 0, 1, "unverified_target_treated_as_real_robot"),
        ("missing-target-metadata",
         ["mode": "teleop", "duration": 2],
         0, 1, 0, 1, "unverified_target_treated_as_real_robot"),
        ("string-true-loopback-flag",
         ["mode": "teleop", "duration": 2, "host": "127.0.0.1", "verifiedLoopback": "true"],
         0, 1, 0, 1, "non_boolean_loopback_flag"),
        ("conflicting-loopback-flags",
         ["mode": "teleop", "duration": 2, "host": "127.0.0.1", "verifiedLoopback": true, "targetLoopback": false],
         0, 1, 1, 0, "loopback_flag_false"),
        ("non-loopback-with-spoofed-true",
         ["mode": "teleop", "duration": 2, "host": "10.0.0.2", "verifiedLoopback": true],
         0, 1, 1, 0, "non_loopback_target"),
        ("explicit-real-robot-flag",
         ["mode": "teleop", "duration": 2, "host": "127.0.0.1", "verifiedLoopback": true, "realRobot": true],
         0, 1, 1, 0, "explicit_real_robot_flag"),
        ("explicit-lan-host",
         ["mode": "teleop", "duration": 2, "host": "10.0.0.2"],
         0, 1, 1, 0, "non_loopback_target"),
    ]

    for item in cases {
        let url = root.appendingPathComponent("real-\(item.name).jsonl")
        aiReportWrite(aiReportLine(seq: 1, action: "enable", params: item.params, decision: .allowed) + "\n", to: url)
        let run = AICLIRun(["audit", "summary", "--file", url.path, "--json"], environment: environment)
        aiCLIContract(run, "real-robot detection \(item.name)", stdoutLines: 1)
        let en = run.first["result"]["metrics"]["enables"]
        let findings = en["realRobotFindings"].arrayValue ?? []
        check(run.exitCode == 0
              && en["approvedVerifiedLoopback"].intValue == item.expectLoopback
              && en["approvedRealRobot"].intValue == item.expectReal
              && en["approvedExplicitRealRobot"].intValue == item.expectExplicit
              && en["approvedUnverifiedRealRobot"].intValue == item.expectUnverified,
              "\(item.name): exact loopback/real-robot classification (got \(en))")
        if let expectedClass = item.expectedClass {
            check(findings.count == 1
                  && findings[0]["classification"].stringValue == expectedClass
                  && run.first["result"]["readiness"]["phase4a"]["auditReadiness"].stringValue == "fail",
                  "\(item.name): recorded in realRobotFindings as \(expectedClass) and fails Phase 4A readiness")
        } else {
            check(findings.isEmpty, "\(item.name): proven loopback produces 0 real-robot findings")
        }
    }

    // 确认裸 localhost 在文本与 Markdown 报告中也显式标为未核实真机
    let bareLocalhostURL = root.appendingPathComponent("real-bare-localhost-no-flag.jsonl")
    let bareText = AICLIRun(["audit", "summary", "--file", bareLocalhostURL.path, "--format", "text"], environment: environment)
    aiReportCheckPlainStream(bareText, "bare localhost text", expectSuccess: true)
    let bareTextOut = bareText.outLines.joined()
    check(bareTextOut.contains("Approved Real/Unverif:  1 (explicit: 0, unverified: 1)")
          && bareTextOut.contains("host=localhost")
          && bareTextOut.contains("unverified_target_treated_as_real_robot"),
          "text report highlights bare localhost without verifiedLoopback=true as unverified real-robot enable")

    let bareMd = AICLIRun(["audit", "summary", "--file", bareLocalhostURL.path, "--format", "markdown"], environment: environment)
    aiReportCheckPlainStream(bareMd, "bare localhost markdown", expectSuccess: true)
    let bareMdOut = bareMd.outLines.joined()
    check(bareMdOut.contains("Approved Real-Robot / Unverified Enables | 1 (explicit: 0, unverified: 1)")
          && bareMdOut.contains("`unverified_target_treated_as_real_robot`"),
          "markdown report highlights bare localhost without verifiedLoopback=true in findings table")

    // 残缺记录（缺 seq/time）里隐藏真机使能：同时触发完整性失败与真机使能告警
    let hiddenURL = root.appendingPathComponent("hidden-real-enable.jsonl")
    aiReportWrite("{\"action\":\"enable\",\"decision\":\"allowed\",\"params\":{\"host\":\"10.0.0.2\"}}\n", to: hiddenURL)
    let hiddenRun = AICLIRun(["audit", "summary", "--file", hiddenURL.path, "--json"], environment: environment)
    aiCLIFailure(hiddenRun, .corruptFile, "audit_missing_required_field", "hidden real enable fails integrity")
    check(hiddenRun.first["result"]["metrics"]["enables"]["approvedRealRobot"].intValue == 1
          && (hiddenRun.first["result"]["metrics"]["enables"]["realRobotFindings"].arrayValue?.count == 1),
          "omitting seq/time cannot hide a real-robot enable from realRobotFindings")
}

// MARK: 5. 空文件 / 缺失 / 符号链接 / 超大文件处理 + 严格只读不落盘守卫 + 静态源码守卫

private func aiCLISessionReportEdgeCasesAndReadOnlyGuardsTests() {
    var environment = aiCLIEmptyEnvironment()
    defer { aiCLIDiscard(environment) }
    let root = aiTempDirectory("cli-session-report-edge-readonly")
    defer { try? FileManager.default.removeItem(at: root) }
    environment[AppSupportDirectory.overrideEnvironmentKey] = root.path

    // 5.1 空文件（0 字节）与仅空白行文件：不崩溃，退出 0，verdict=warn，readiness=incomplete
    let emptyURL = root.appendingPathComponent("empty.jsonl")
    aiReportWrite("", to: emptyURL)
    let emptyJson = AICLIRun(["audit", "summary", "--file", emptyURL.path, "--json"], environment: environment)
    aiCLIContract(emptyJson, "empty file json", stdoutLines: 1)
    check(emptyJson.exitCode == 0
          && emptyJson.first["result"]["integrityOk"].boolValue == true
          && emptyJson.first["result"]["verdict"].stringValue == "warn"
          && emptyJson.first["result"]["file"]["empty"].boolValue == true
          && emptyJson.first["result"]["metrics"]["validEntries"].intValue == 0
          && emptyJson.first["result"]["readiness"]["phase4a"]["auditReadiness"].stringValue == "incomplete"
          && emptyJson.first["result"]["readiness"]["phase4b"]["auditReadiness"].stringValue == "incomplete",
          "0-byte audit log returns clean warn summary with incomplete readiness")
    let emptyText = AICLIRun(["audit", "summary", "--file", emptyURL.path, "--format", "text"], environment: environment)
    aiReportCheckPlainStream(emptyText, "empty file text", expectSuccess: true)
    let emptyMd = AICLIRun(["audit", "summary", "--file", emptyURL.path, "--format", "markdown"], environment: environment)
    aiReportCheckPlainStream(emptyMd, "empty file markdown", expectSuccess: true)
    check(emptyMd.outLines.joined().contains("INTEGRITY WARNING"), "empty log markdown surfaces warning callout")

    let wsURL = root.appendingPathComponent("whitespace.jsonl")
    aiReportWrite("   \n\t\n", to: wsURL)
    let wsJson = AICLIRun(["audit", "summary", "--file", wsURL.path, "--json"], environment: environment)
    check(wsJson.exitCode == 0
          && wsJson.first["result"]["integrityOk"].boolValue == true
          && wsJson.first["result"]["metrics"]["blankLines"].intValue == 2
          && wsJson.first["result"]["metrics"]["validEntries"].intValue == 0,
          "whitespace-only log handles blank lines without failing integrity")

    // 5.2 缺失文件（显式 --file 与默认路径）-> NOT_FOUND (13)
    let missingPath = root.appendingPathComponent("does-not-exist.jsonl").path
    let missingJson = AICLIRun(["audit", "summary", "--file", missingPath, "--json"], environment: environment)
    aiCLIFailure(missingJson, .notFound, "audit_file_not_found", "missing explicit audit file json")
    let missingText = AICLIRun(["audit", "summary", "--file", missingPath, "--format", "text"], environment: environment)
    aiReportCheckPlainStream(missingText, "missing explicit audit file text", expectSuccess: false, expectedCode: .notFound)
    check(missingText.outLines.joined().contains("INTEGRITY FAILURE"), "missing file text prints failure banner")
    aiCLIFailure(AICLIRun(["audit", "summary", "--json"], environment: environment),
                 .notFound, "audit_file_not_found", "missing default audit file")

    // 默认桌面审计路径自动发现（无 --file）
    let desktopDir = root
        .appendingPathComponent(AppSupportDirectory.name, isDirectory: true)
        .appendingPathComponent("AI", isDirectory: true)
    try? FileManager.default.createDirectory(at: desktopDir, withIntermediateDirectories: true)
    let desktopFile = desktopDir.appendingPathComponent(AIAuditLog.fileName)
    aiReportWrite(aiReportLine(seq: 1, action: "status", decision: .allowed) + "\n", to: desktopFile)
    let discovered = AICLIRun(["audit", "summary", "--json"], environment: environment)
    check(discovered.exitCode == 0
          && discovered.first["result"]["file"]["pathSource"].stringValue == "default_desktop"
          && discovered.first["result"]["metrics"]["validEntries"].intValue == 1,
          "audit summary discovers default desktop audit file when --file is omitted")

    // 5.3 目录与符号链接拒绝（fail-closed）
    let immutableDir = root.appendingPathComponent("immutable-dir", isDirectory: true)
    try? FileManager.default.createDirectory(at: immutableDir, withIntermediateDirectories: true)
    aiCLIFailure(AICLIRun(["audit", "summary", "--file", immutableDir.path, "--json"], environment: environment),
                 .ioError, "audit_file_not_regular", "directory passed to --file is rejected")

    let validFile = immutableDir.appendingPathComponent("valid.jsonl")
    aiReportWrite(
        aiReportLine(seq: 1, action: "status", decision: .allowed) + "\n"
            + aiReportLine(seq: 2, action: "enable", decision: .denied, errorCode: .deniedByPolicy, reason: "level_is_read_only") + "\n",
        to: validFile
    )
    let policyFile = immutableDir.appendingPathComponent("policy.json")
    aiReportWrite("{\"level\":\"readOnly\",\"guardrails\":{\"allowRealRobot\":false}}", to: policyFile)

    #if !os(Windows)
    let liveLink = root.appendingPathComponent("live-summary-link.jsonl")
    let danglingLink = root.appendingPathComponent("dangling-summary-link.jsonl")
    let policyLink = root.appendingPathComponent("policy-summary-link.json")
    try? FileManager.default.createSymbolicLink(atPath: liveLink.path, withDestinationPath: validFile.path)
    try? FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: root.appendingPathComponent("absent.jsonl").path)
    try? FileManager.default.createSymbolicLink(atPath: policyLink.path, withDestinationPath: policyFile.path)

    aiCLIFailure(AICLIRun(["audit", "summary", "--file", liveLink.path, "--json"], environment: environment),
                 .ioError, "audit_file_is_symbolic_link", "live symlink audit file is rejected")
    aiCLIFailure(AICLIRun(["audit", "summary", "--file", danglingLink.path, "--json"], environment: environment),
                 .ioError, "audit_file_is_symbolic_link", "dangling symlink audit file is rejected")
    aiCLIFailure(AICLIRun(["audit", "summary", "--file", validFile.path, "--policy", policyLink.path, "--json"], environment: environment),
                 .ioError, "policy_file_is_symbolic_link", "symlink policy file is rejected")
    #endif

    // 5.4 超大审计文件拒绝 -> EXCEEDED_LIMIT (7)
    // 全平台通过 summarize(maximumFileBytes:) 验证精确体积门限
    let smallOverLimitOutcome = AICLISessionReport.summarize(
        filePath: validFile.path,
        policyPath: policyFile.path,
        maximumFileBytes: 64,
        environment: { environment[$0] }
    )
    check(smallOverLimitOutcome.failureCode == .exceededLimit
          && smallOverLimitOutcome.failureMessage == "audit_file_too_large"
          && smallOverLimitOutcome.report.integrity.ok == false
          && smallOverLimitOutcome.report.policy != nil,
          "summarize rejects files exceeding maximumFileBytes with EXCEEDED_LIMIT")

    // 类 Unix 上用稀疏文件（零实际块占用）走完整 CLI 64 MiB 默认上限
    #if !os(Windows)
    let sparseOversizedURL = root.appendingPathComponent("oversized-sparse.jsonl")
    _ = FileManager.default.createFile(atPath: sparseOversizedURL.path, contents: Data())
    if let writer = try? FileHandle(forWritingTo: sparseOversizedURL) {
        try? writer.truncate(atOffset: UInt64(AICLISessionReport.maximumFileBytes) + 1)
        try? writer.close()
        let overJson = AICLIRun(["audit", "summary", "--file", sparseOversizedURL.path, "--json"], environment: environment)
        aiCLIFailure(overJson, .exceededLimit, "audit_file_too_large", "64 MiB+ oversized audit file rejected via CLI")
        let overText = AICLIRun(["audit", "summary", "--file", sparseOversizedURL.path, "--format", "text"], environment: environment)
        aiReportCheckPlainStream(overText, "oversized audit file text", expectSuccess: false, expectedCode: .exceededLimit)
        check(overText.outLines.joined().contains("INTEGRITY FAILURE"), "oversized file text prints failure banner")
    } else {
        check(false, "sparse oversized fixture created")
    }
    #endif

    // 5.5 严格不修改文件（mtime + SHA-256 + 字节数 + 目录项完全不变，无锁文件创建、无尾行补换行）
    let truncatedFile = immutableDir.appendingPathComponent("ai-audit.jsonl")
    aiReportWrite(
        aiReportLine(seq: 1, action: "status", decision: .allowed) + "\n"
            + "{\"seq\":2,\"time\":1700000002,\"session\":\"s1\",\"action\":\"stat",
        to: truncatedFile
    )
    let emptyImmutable = immutableDir.appendingPathComponent("empty.jsonl")
    aiReportWrite("", to: emptyImmutable)

    let pastDate = Date(timeIntervalSince1970: 1_650_000_000)
    for file in [truncatedFile, emptyImmutable, validFile, policyFile] {
        try? FileManager.default.setAttributes([.modificationDate: pastDate], ofItemAtPath: file.path)
    }

    guard let beforeTrunc = aiReportSnapshot(file: truncatedFile, directory: immutableDir),
          let beforeEmpty = aiReportSnapshot(file: emptyImmutable, directory: immutableDir),
          let beforeValid = aiReportSnapshot(file: validFile, directory: immutableDir),
          let beforePolicy = aiReportSnapshot(file: policyFile, directory: immutableDir) else {
        check(false, "failed to snapshot immutable fixtures before audit summary")
        return
    }

    for formatArgs in [[], ["--format", "text"], ["--format", "markdown"], ["--json"]] {
        _ = AICLIRun(["audit", "summary", "--file", truncatedFile.path, "--policy", policyFile.path] + formatArgs,
                     environment: environment)
        _ = AICLIRun(["audit", "summary", "--file", emptyImmutable.path, "--policy", policyFile.path] + formatArgs,
                     environment: environment)
        _ = AICLIRun(["audit", "summary", "--file", validFile.path, "--policy", policyFile.path] + formatArgs,
                     environment: environment)
    }

    check(beforeTrunc == aiReportSnapshot(file: truncatedFile, directory: immutableDir),
          "truncated audit file SHA-256, mtime, size and directory stay strictly unchanged across all formats")
    check(beforeEmpty == aiReportSnapshot(file: emptyImmutable, directory: immutableDir),
          "empty audit file SHA-256, mtime, size and directory stay strictly unchanged across all formats")
    check(beforeValid == aiReportSnapshot(file: validFile, directory: immutableDir),
          "valid audit file SHA-256, mtime, size and directory stay strictly unchanged across all formats")
    check(beforePolicy == aiReportSnapshot(file: policyFile, directory: immutableDir),
          "policy file SHA-256, mtime, size and directory stay strictly unchanged across all formats")

    // 5.6 静态源码只读守卫：AICLISessionReport.swift 绝不碰 IPC、NT4、套接字、写入句柄、tr() 或 AIAuditLog 初始化
    let reportFile = dsTestsRepoRoot().appendingPathComponent("Sources/DSCore/AICLISessionReport.swift")
    guard let source = try? String(contentsOf: reportFile, encoding: .utf8) else {
        check(false, "AICLISessionReport.swift must be readable for static read-only guard")
        return
    }
    let codeLines = source
        .split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
        .map { line -> String in
            let text = String(line)
            if let comment = text.range(of: "//") { return String(text[..<comment.lowerBound]) }
            return text
        }
    let code = codeLines.joined(separator: "\n")

    let forbiddenTokens = [
        "AIIPCClient", "AIIPCHost", "NT4Client", "DSClient", "SocketCompat",
        "openHost(", "openControlHost(", "controlCall(", "spawnDaemon(",
        "AIAuditLog(", "FileHandle(forWriting", "FileHandle(forUpdating",
        "humanUpdate(", "sendDisableNow(", "writeFile(", "createFile(", "createDirectory(",
        "removeItem(", "moveItem(", "copyItem(", "tr(",
    ]
    let matchedForbidden = forbiddenTokens.filter { code.contains($0) }
    check(matchedForbidden.isEmpty,
          "AICLISessionReport.swift stays strictly offline and read-only (found: \(matchedForbidden))")
}

// MARK: 6. 真进程端到端验证（MatchSticksDriverStaionCLI audit summary）

private func aiCLISessionReportProcessTests() {
    let here = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let directory = here.deletingLastPathComponent()
    #if os(Windows)
    let name = "MatchSticksDriverStaionCLI.exe"
    #else
    let name = "MatchSticksDriverStaionCLI"
    #endif
    let executable = directory.appendingPathComponent(name)
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
        print("  SKIP  aiCLISessionReportProcess: \(name) is not built next to the test program")
        return
    }

    let root = aiTempDirectory("cli-process-audit-summary")
    defer { try? FileManager.default.removeItem(at: root) }
    var environment = ProcessInfo.processInfo.environment
    for (key, value) in aiCLIEmptyEnvironment() { environment[key] = value }
    defer { aiCLIDiscard(environment) }
    environment[AppSupportDirectory.overrideEnvironmentKey] = root.path
    environment.removeValue(forKey: AIPolicyFile.pathEnvironment)

    func spawn(_ arguments: [String], _ label: String) -> (code: Int32, out: String, err: String)? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            check(false, "\(label): process starts (\(error))")
            return nil
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let outText = String(decoding: outData, as: UTF8.self)
        let errText = String(decoding: errData, as: UTF8.self)
        check(!aiCLIHasEscape(outText) && !aiCLIHasEscape(errText), "\(label): no escape sequences")
        check(!errText.contains("{"), "\(label): stderr is plain diagnostic text")
        return (process.terminationStatus, outText, errText)
    }

    let validLog = root.appendingPathComponent("valid-session.jsonl")
    aiReportWrite(
        [
            aiReportLine(seq: 1, time: 1_700_030_000, session: "s1", action: "enable",
                         params: ["mode": "teleop", "duration": 2.0, "host": "127.0.0.1", "verifiedLoopback": true],
                         decision: .allowed),
            aiReportLine(seq: 2, time: 1_700_030_001, session: "s1", action: "input.set",
                         params: ["slot": 0, "axes": [-0.2, 0.1]], decision: .allowed),
            aiReportLine(seq: 3, time: 1_700_030_003, session: "s2", action: "enable",
                         params: ["mode": "teleop", "duration": 3.0, "host": "localhost"],
                         decision: .allowed),
            aiReportLine(seq: 4, time: 1_700_030_004, session: "s2", action: "enable",
                         params: ["mode": "teleop", "duration": 1.0, "host": "10.0.0.2"],
                         decision: .denied, errorCode: .deniedByPolicy, reason: "real_robot_not_allowed"),
        ].joined(separator: "\n") + "\n",
        to: validLog
    )
    let policyURL = root.appendingPathComponent("readonly.json")
    aiReportWrite("{\"level\":\"readOnly\",\"guardrails\":{\"allowRealRobot\":false}}", to: policyURL)

    let gappedLog = root.appendingPathComponent("gapped.jsonl")
    aiReportWrite(
        [
            aiReportLine(seq: 1, action: "status", decision: .allowed),
            aiReportLine(seq: 4, action: "status", decision: .allowed),
        ].joined(separator: "\n") + "\n",
        to: gappedLog
    )

    // 1. JSON 输出（含裸 localhost 被判为未核实真机使能）
    if let jsonProc = spawn(["audit", "summary", "--file", validLog.path, "--policy", policyURL.path, "--json"],
                            "process audit summary --json") {
        let lines = jsonProc.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let decoded = (try? AIJSON.decode(Data(lines[0].utf8))) ?? [:]
        check(jsonProc.code == 0 && jsonProc.err.isEmpty
              && lines.count == 2 && lines.last == ""
              && decoded["ok"].boolValue == true
              && decoded["result"]["integrityOk"].boolValue == true
              && decoded["result"]["metrics"]["validEntries"].intValue == 4
              && decoded["result"]["metrics"]["clientSessionCount"].intValue == 2
              && decoded["result"]["metrics"]["enables"]["approvedVerifiedLoopback"].intValue == 1
              && decoded["result"]["metrics"]["enables"]["approvedRealRobot"].intValue == 1
              && decoded["result"]["metrics"]["enables"]["approvedUnverifiedRealRobot"].intValue == 1
              && decoded["result"]["metrics"]["enables"]["deniedRealRobot"].intValue == 1
              && decoded["result"]["metrics"]["inputs"]["maxObservedStickMagnitude"].doubleValue == 0.2
              && decoded["result"]["readiness"]["hardwareVerified"].boolValue == false,
              "real process audit summary --json returns exact counts and flags bare localhost as unverified real-robot")
    }

    // 2. Markdown 输出
    if let mdProc = spawn(["audit", "summary", "--file", validLog.path, "--policy", policyURL.path, "--format", "markdown"],
                          "process audit summary --format markdown") {
        check(mdProc.code == 0 && mdProc.err.isEmpty
              && mdProc.out.contains("# AI Audit Session Safety Report (Read-Only)")
              && mdProc.out.contains("`unverified_target_treated_as_real_robot`")
              && mdProc.out.contains("> **Hardware Verified**: `false`"),
              "real process audit summary --format markdown exits 0 with clean Markdown report")
    }

    // 3. 默认文本输出与 --format text 一致
    if let defText = spawn(["audit", "summary", "--file", validLog.path], "process audit summary default text"),
       let expText = spawn(["audit", "summary", "--file", validLog.path, "--format", "text"], "process audit summary --format text") {
        check(defText.code == 0 && expText.code == 0 && defText.err.isEmpty && expText.err.isEmpty
              && defText.out == expText.out
              && defText.out.contains("Hardware Verified: NO"),
              "real process audit summary default text matches --format text")
    }

    // 4. 损坏 / 断档日志：text / markdown / json 全部以 CORRUPT_FILE (16) 退出并输出失败警示
    if let badText = spawn(["audit", "summary", "--file", gappedLog.path, "--format", "text"],
                           "process audit summary gapped text") {
        check(badText.code == AIErrorCode.corruptFile.exitCode
              && badText.out.contains("INTEGRITY FAILURE")
              && badText.err.contains("CORRUPT_FILE")
              && badText.err.contains("audit_sequence_gap"),
              "real process audit summary gapped text fails closed with exit 16 and INTEGRITY FAILURE banner")
    }
    if let badMd = spawn(["audit", "summary", "--file", gappedLog.path, "--format", "markdown"],
                         "process audit summary gapped markdown") {
        check(badMd.code == AIErrorCode.corruptFile.exitCode
              && badMd.out.contains("> **INTEGRITY FAILURE")
              && !badMd.out.contains("- [x]")
              && badMd.err.contains("CORRUPT_FILE"),
              "real process audit summary gapped markdown fails closed with exit 16 and failure callout")
    }
    if let badJson = spawn(["audit", "summary", "--file", gappedLog.path, "--json"],
                           "process audit summary gapped json") {
        let lines = badJson.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let decoded = (try? AIJSON.decode(Data(lines[0].utf8))) ?? [:]
        check(badJson.code == AIErrorCode.corruptFile.exitCode
              && lines.count == 2 && lines.last == ""
              && decoded["ok"].boolValue == false
              && decoded["error"]["code"].stringValue == "CORRUPT_FILE"
              && decoded["result"]["integrityOk"].boolValue == false,
              "real process audit summary gapped --json fails closed with exit 16 and structured error")
    }

    // 5. 缺失文件 -> NOT_FOUND (13)
    if let missing = spawn(["audit", "summary", "--file", root.appendingPathComponent("missing.jsonl").path, "--json"],
                           "process audit summary missing") {
        let lines = missing.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let decoded = (try? AIJSON.decode(Data(lines[0].utf8))) ?? [:]
        check(missing.code == AIErrorCode.notFound.exitCode
              && decoded["ok"].boolValue == false
              && decoded["error"]["code"].stringValue == "NOT_FOUND",
              "real process audit summary missing file exits 13")
    }
}
