import Foundation
import DSCore

// MARK: - AI CLI Phase 2 的协议契约（ADR-0023）
//
// 这一组只用 Phase 1 就有的公开接口：命令行解析、方法表、schema 的文字、宿主对控制类方法的态度。
// 它先于实现写好：实现之前跑是红的——控制类命令还是 METHOD_NOT_FOUND，schema 还写着「没有使能方法」。
// 需要新接口的用例（无头宿主、run-step、仿真闭环）在 AIPhase2* 的其余几组里，随实现一起落地。

/// Phase 2 新增的控制类方法，顺序即方法表里的顺序。
let aiPhase2ControlMethods = ["sim.start", "sim.stop", "mode.set", "enable", "lease.renew", "disable", "input.set",
                              "input.clear", "nt.set", "practice.start", "practice.stop", "run.step"]

func runAIPhase2ContractTests() {
    runTest("aiPhase2MethodTable", aiPhase2MethodTableTests)
    runTest("aiPhase2CLIParsing", aiPhase2CLIParsingTests)
    runTest("aiPhase2SchemaWording", aiPhase2SchemaWordingTests)
    runTest("aiPhase2HostWithoutControl", aiPhase2HostWithoutControlTests)
}

// MARK: 方法表

func aiPhase2MethodTableTests() {
    let names = AIIPC.methodNames
    check(Array(names.prefix(10)) == ["schema", "policy", "status", "watch", "nt.list", "nt.get", "nt.watch",
                                      "console.tail", "logs.list", "logs.export"],
          "the ten read-only methods stay first and unchanged (\(names))")
    check(Array(names.dropFirst(10)) == aiPhase2ControlMethods, "the control methods follow the read-only ten (\(names))")
    check(AIIPC.methods.filter { $0.readKind != nil }.map(\.name) == ["status", "watch", "console.tail", "logs.list", "logs.export"],
          "the data reads still name a permission kind")
    check(AIIPC.methods.filter { $0.streaming }.map(\.name) == ["watch", "nt.watch", "run.step"],
          "run.step is the third streaming method (\(AIIPC.methods.filter { $0.streaming }.map(\.name)))")
    check(AIIPC.permanentlyAbsentMethodsStayAbsent, "the permanently absent methods stay absent")
    for name in names {
        check(!name.contains("reset") && !name.contains("reboot") && !name.contains("restart") && !name.contains("approval")
              && !name.contains("policy.") && !name.contains("estop"),
              "\(name) does not hint at an e-stop reset, a policy change, a maintenance action or an approval")
    }
    check(AIIPC.protocolVersion == 1, "control methods join protocol version 1 as an additive change")
    for method in AIIPC.methods where aiPhase2ControlMethods.contains(method.name) {
        check(!method.summary.isEmpty && method.parameters.objectValue != nil && method.result.objectValue != nil,
              "\(method.name) documents its parameters and result")
    }
}

// MARK: 命令行解析

func aiPhase2CLIParsingTests() {
    let empty = aiCLIEmptyEnvironment()
    defer { aiCLIDiscard(empty) }
    // 端点故意不合法：这些命令要真的走到「连宿主」那一步才对，拿到的应是 INVALID_ARGUMENT 而不是 METHOD_NOT_FOUND
    let unreachable = ["--endpoint", "relative/path"]

    // 解析期就报出来的错：还没碰任何宿主
    let malformed: [([String], String, String)] = [
        (["enable"], "INVALID_ARGUMENT", "enable_duration_required"),
        (["enable", "--duration", "0"], "INVALID_ARGUMENT", "invalid_duration"),
        (["enable", "--duration", "-1"], "INVALID_ARGUMENT", "invalid_duration"),
        (["enable", "--duration", "x"], "INVALID_ARGUMENT", "invalid_duration"),
        (["enable", "--duration", "nan"], "INVALID_ARGUMENT", "invalid_duration"),
        (["enable", "--duration", "inf"], "INVALID_ARGUMENT", "invalid_duration"),
        (["enable", "--duration", "2", "--mode", "bogus"], "INVALID_ARGUMENT", "invalid_mode"),
        (["mode", "set"], "INVALID_ARGUMENT", "mode_required"),
        (["mode", "set", "bogus"], "INVALID_ARGUMENT", "invalid_mode"),
        (["mode", "set", "practice"], "INVALID_ARGUMENT", "invalid_mode"),
        (["input", "set", "--slot", "6"], "INVALID_ARGUMENT", "invalid_slot"),
        (["input", "set", "--slot", "-1"], "INVALID_ARGUMENT", "invalid_slot"),
        (["input", "set", "--axes", "x"], "INVALID_ARGUMENT", "invalid_axes"),
        (["input", "set", "--axes", "nan"], "INVALID_ARGUMENT", "invalid_axes"),
        (["input", "set", "--axes", "inf"], "INVALID_ARGUMENT", "invalid_axes"),
        (["input", "set", "--buttons", "zz"], "INVALID_ARGUMENT", "invalid_buttons"),
        (["input", "set", "--povs", "400"], "INVALID_ARGUMENT", "invalid_povs"),
        (["nt", "set"], "INVALID_ARGUMENT", "nt_set_usage"),
        (["nt", "set", "/X"], "INVALID_ARGUMENT", "nt_set_usage"),
        (["nt", "set", "/X", "double"], "INVALID_ARGUMENT", "nt_set_usage"),
        (["nt", "set", "relative", "double", "1"], "INVALID_ARGUMENT", "invalid_topic"),
        (["nt", "set", "/X", "number", "1"], "INVALID_ARGUMENT", "invalid_type"),
        (["nt", "set", "/X", "int", "1.5"], "INVALID_ARGUMENT", "invalid_value"),
        (["nt", "set", "/X", "boolean", "1"], "INVALID_ARGUMENT", "invalid_value"),
        (["nt", "set", "/X", "double", "nan"], "INVALID_ARGUMENT", "invalid_value"),
        (["nt", "set", "/X", "int[]", "1,2.5"], "INVALID_ARGUMENT", "invalid_value"),
        (["nt", "set", "/X", "double[]", "1,x"], "INVALID_ARGUMENT", "invalid_value"),
        (["nt", "set", "/X", "raw", "not*base64"], "INVALID_ARGUMENT", "invalid_value"),
        (["run-step"], "INVALID_ARGUMENT", "duration_required"),
        (["run-step", "--duration", "0"], "INVALID_ARGUMENT", "invalid_duration"),
        (["run-step", "--duration", "1", "--mode", "bogus"], "INVALID_ARGUMENT", "invalid_mode"),
        (["run-step", "--duration", "1", "--set", "bogus"], "INVALID_ARGUMENT", "invalid_param"),
        (["run-step", "--duration", "1", "--set", "/X=number:1"], "INVALID_ARGUMENT", "invalid_type"),
        (["run-step", "--duration", "1", "--set", "/X=double:x"], "INVALID_ARGUMENT", "invalid_value"),
        (["run-step", "--duration", "1", "--step", "relative=double:1"], "INVALID_ARGUMENT", "invalid_topic"),
        (["run-step", "--duration", "1", "--sample", "relative"], "INVALID_ARGUMENT", "invalid_topic"),
        (["run-step", "--duration", "1", "--interval-ms", "15"], "INVALID_ARGUMENT", "invalid_interval_ms"),
        (["run-step", "--duration", "1", "--interval-ms", "1020"], "INVALID_ARGUMENT", "invalid_interval_ms"),
        (["run-step", "--duration", "1", "--settle-ms", "5000"], "INVALID_ARGUMENT", "invalid_settle_ms"),
        (["run-step", "--duration", "1", "--input", "bogus"], "INVALID_ARGUMENT", "invalid_input"),
        (["run-step", "--duration", "1", "--response", "relative"], "INVALID_ARGUMENT", "invalid_topic"),
        (["sim", "start", "--plant", "bogus"], "INVALID_ARGUMENT", "invalid_plant"),
        (["sim", "start", "--seed", "x"], "INVALID_ARGUMENT", "invalid_seed"),
        (["sim", "start", "--sim", "bogus"], "INVALID_ARGUMENT", "invalid_simulator"),
        (["sim", "start", "--host", ""], "INVALID_ARGUMENT", "option_--host_is_empty"),
        (["sim", "start", "--port", "0"], "INVALID_ARGUMENT", "invalid_port"),
        (["sim", "start", "--nt-port", "65536"], "INVALID_ARGUMENT", "invalid_nt_port"),
        (["sim", "start", "--tcp-port", "65536"], "INVALID_ARGUMENT", "invalid_tcp_port"),
        (["sim", "start", "--port", "5810"], "INVALID_ARGUMENT", "host_required"),
        (["sim", "start", "--host", "127.0.0.1"], "INVALID_ARGUMENT", "host_needs_ports"),
        (["sim", "start", "--host", "127.0.0.1", "--port", "5810"], "INVALID_ARGUMENT", "host_needs_ports"),
        (["nt", "set", "/X", "double", "1", "--host", "127.0.0.1"], "INVALID_ARGUMENT", "direct_write_not_supported"),
        (["practice", "start", "--auto", "-1"], "INVALID_ARGUMENT", "invalid_auto"),
        (["practice", "start", "--teleop", "x"], "INVALID_ARGUMENT", "invalid_teleop"),
    ]
    for (arguments, code, message) in malformed {
        let run = AICLIRun(arguments, environment: empty)
        aiCLIContract(run, "phase 2 arguments", stdoutLines: 1)
        check(run.exitCode == 2 && aiCLIError(run)?.code == code && aiCLIError(run)?.message == message,
              "\(arguments.joined(separator: " ")) is \(code) \(message) (got \(String(describing: aiCLIError(run))))")
    }

    // 真的走到了「连宿主」这一步：端点不合法，所以报的是端点
    let reaching: [[String]] = [
        ["sim", "start"], ["sim", "stop"], ["mode", "set", "teleop"], ["enable", "--duration", "1"], ["disable"],
        ["input", "set", "--axes", "0.5"], ["input", "clear"], ["nt", "set", "/X", "double", "1"],
        ["practice", "start"], ["practice", "stop"], ["run-step", "--duration", "1"],
    ]
    for arguments in reaching {
        aiCLIFailure(AICLIRun(arguments + unreachable, environment: empty), .invalidArgument, "invalid_endpoint",
                     "a control command reaches the host step")
    }
    // 没有宿主、也没有仿真器挂着：控制类命令报宿主不在，并提示先 sim start；不会自己拉起守护进程
    for arguments in reaching.dropFirst(1) {
        let run = AICLIRun(arguments, environment: empty)
        aiCLIFailure(run, .unavailable, "desktop_host_not_running", "a control command without a host")
        check(run.first["hint"].stringValue == "run sim start first", "the refusal says how to get a host (\(run.first))")
    }

    // 多出来的词仍然是 METHOD_NOT_FOUND，和只读命令同一个口径
    for arguments in [["mode", "set", "teleop", "extra"], ["disable", "extra"], ["input", "clear", "extra"],
                      ["sim", "stop", "extra"], ["practice", "stop", "extra"], ["nt", "set", "/X", "double", "1", "extra"]] {
        aiCLIFailure(AICLIRun(arguments + unreachable, environment: empty), .methodNotFound, "unknown_command",
                     "extra words on a control command")
    }
    // 不认识的选项不猜
    for (arguments, message) in [(["enable", "--duration", "1", "--for", "5"], "unknown_option_--for"),
                                 (["status", "--set", "/X=double:1"], "unknown_option_--set"),
                                 (["disable", "--sample", "/X"], "unknown_option_--sample"),
                                 (["run-step", "--duration", "1", "--duration", "2"], "option_--duration_repeated"),
                                 (["sim", "start", "--seed", "1", "--seed", "2"], "option_--seed_repeated")] as [([String], String)] {
        let run = AICLIRun(arguments, environment: empty)
        check(run.exitCode == 2 && aiCLIError(run)?.message == message, "\(arguments) is \(message)")
    }
    // 控制类命令的 --host 写非回环地址：解析期就按策略拒，还是 DENIED_BY_POLICY
    aiCLIFailure(AICLIRun(["enable", "--duration", "1", "--host", "10.0.0.2"] + unreachable, environment: empty),
                 .deniedByPolicy, "non_loopback_target", "a non-loopback target is refused before anything else")
    aiCLIFailure(AICLIRun(["nt", "set", "/X", "double", "1", "--host", "192.168.1.5"] + unreachable, environment: empty),
                 .deniedByPolicy, "non_loopback_target", "a NetworkTables write to a non-loopback target")
    aiCLIFailure(AICLIRun(["sim", "start", "--host", "localhost.evil.example"] + unreachable, environment: empty),
                 .deniedByPolicy, "non_loopback_target", "a simulator request naming a non-loopback host")
    aiCLIFailure(AICLIRun(["run-step", "--duration", "1", "--host", "172.22.11.2"] + unreachable, environment: empty),
                 .deniedByPolicy, "non_loopback_target", "a run-step naming a non-loopback host")

    // 永久不存在的命令：各种写法照旧 METHOD_NOT_FOUND
    let absent = [["estop", "reset"], ["reset", "estop"], ["estop_reset"], ["estop.reset"], ["policy", "set", "fullAccess"],
                  ["policy_set"], ["policy", "fullAccess"], ["policy", "level", "simOnly"], ["sim", "reset-estop"],
                  ["reboot"], ["robot", "reboot"], ["restart"], ["robot", "restart-code"], ["estop"],
                  ["unestop"], ["disable", "estop"], ["policy", "set", "simOnly"], ["sim", "set-policy"]]
    for arguments in absent {
        aiCLIFailure(AICLIRun(arguments + unreachable, environment: empty), .methodNotFound, "unknown_command",
                     "\(arguments.joined(separator: " ")) stays METHOD_NOT_FOUND")
    }
    check(absent.count >= 15, "every spelling of a permanently absent command was tried (\(absent.count))")
}

// MARK: schema 与自描述

func aiPhase2SchemaWordingTests() {
    let schema = AIIPC.schemaJSON(limits: [:])
    check(schema["protocol"].intValue == 1 && schema["ceiling"].stringValue == "sim-only",
          "the protocol's ceiling is sim-only (\(schema["ceiling"].stringValue ?? "nil"))")
    check(schema["methods"].arrayValue?.count == AIIPC.methods.count, "schema lists every method")
    check(schema["absent"]["methods"].arrayValue?.count == AIPolicy.permanentlyAbsentMethods.count,
          "schema still lists the permanently absent methods")
    let statement = schema["absent"]["statement"].stringValue ?? ""
    check(statement.contains("no method to reset the e-stop") && statement.contains("change the AI policy"),
          "schema states in words that e-stop reset and policy change do not exist (\(statement))")
    check(!statement.contains("no method to enable"), "schema no longer claims that there is no enable method")

    // run-step 的限额写进 schema，AI 先读边界再规划
    let runStep = schema["control"]["runStep"]
    check(runStep["maximumTopics"].intValue == 32, "schema documents the topic limit (\(runStep))")
    check(runStep["maximumSeriesValues"].intValue == 30_000, "schema documents the series budget")
    check(runStep["sampleIntervalTicks"].stringValue == "1..50", "schema documents the sample interval in ticks")
    check(runStep["settleTicks"].stringValue == "0..100", "schema documents the settle range in ticks")
    check(runStep["tickHz"].intValue == 50, "schema documents the control rate")
    check(schema["control"]["ceiling"].stringValue == "sim-only", "control is bounded by the sim-only ceiling")
    check(schema["control"]["loopbackOnly"].boolValue == true, "schema says control only ever reaches loopback")

    // 新增一个稳定错误码：另一个会话发了 disable。退出码顺延，继续避开 shell 另有含义的数
    let stop = AIErrorCode(rawValue: "ABORTED_BY_STOP_REQUEST")
    check(stop?.exitCode == 18, "ABORTED_BY_STOP_REQUEST exists with exit code 18 (\(String(describing: stop?.exitCode)))")
    check(stop?.summary.isEmpty == false, "the new error code carries a summary")
    var distinct = Set<Int32>()
    for code in AIErrorCode.allCases where code != .methodNotFound { distinct.insert(code.exitCode) }
    check(distinct.count == AIErrorCode.allCases.count - 1, "error codes still map to distinct exit codes")
    check(AIErrorCode.allCases.allSatisfy { $0.exitCode != 0 && $0.exitCode != 1 && !(126...165).contains($0.exitCode) },
          "no exit code collides with what the shell already uses")
    check(AIErrorCode.methodNotFound.summary.contains("e-stop reset") && !AIErrorCode.methodNotFound.summary.contains("never includes enable"),
          "METHOD_NOT_FOUND's summary no longer claims enable is absent")
    check(schema["errorCodes"].arrayValue?.count == AIErrorCode.allCases.count, "schema documents every error code")

    // CLI 的自描述跟着协议走
    let empty = aiCLIEmptyEnvironment()
    defer { aiCLIDiscard(empty) }
    let headless = AICLIRun(["schema"], environment: empty)
    aiCLIContract(headless, "headless schema", stdoutLines: 1)
    check(headless.exitCode == 0 && headless.first["result"]["host"].boolValue == false
          && headless.first["result"]["ceiling"].stringValue == "sim-only"
          && headless.first["result"]["methods"].arrayValue?.count == AIIPC.methods.count,
          "the CLI's hostless schema reports the sim-only ceiling and every method")
    let version = AICLIRun(["--version"], environment: empty)
    check(version.exitCode == 0 && version.first["result"]["ceiling"].stringValue == "sim-only", "--version reports the sim-only ceiling")
    let help = AICLIRun(["--help"], environment: empty)
    check(help.exitCode == 0, "--help succeeds")
    let commands = help.first["result"]["commands"].arrayValue?.compactMap { $0["command"].stringValue } ?? []
    check(commands == ["schema", "policy", "status", "watch", "nt list", "nt get <topic>", "nt watch [prefix]", "console tail",
                       "logs export <path>", "doctor", "audit verify", "audit summary", "sim start", "sim stop", "mode set <mode>", "enable", "disable", "input set",
                       "input clear", "nt set <topic> <type> <value>", "practice start", "practice stop", "run-step"],
          "usage lists the read-only commands and then the control commands (\(commands))")
    let notAvailable = help.first["result"]["notAvailable"].stringValue ?? ""
    check(notAvailable.contains("no command to reset the e-stop") && notAvailable.contains("change the AI policy")
          && !notAvailable.contains("no command to enable"),
          "usage states only what does not exist (\(notAvailable))")
    check(help.first["result"]["commands"].arrayValue?.contains { ($0["command"].stringValue ?? "").contains("run-step") && ($0["purpose"].stringValue ?? "").contains("--duration") } == true,
          "usage says run-step needs --duration")
    // 无宿主时 policy 仍是固定的只读策略：CLI 自己永远只有只读，控制要经宿主
    let policy = AICLIRun(["policy"], environment: empty)
    check(policy.exitCode == 0 && policy.first["result"]["mode"].stringValue == "headless"
          && policy.first["result"]["configuredLevel"].stringValue == "readOnly"
          && policy.first["result"]["policy"]["allows"]["control"].boolValue == false,
          "without a host the CLI itself stays read-only")
}

// MARK: 没有控制后端的宿主

func aiPhase2HostWithoutControlTests() {
    guard let fixture = try? AITestHost(label: "phase2-no-control", policy: AIPolicy(level: .readOnly), publishTokenFile: true) else {
        check(false, "a host fixture without a control backend is built")
        return
    }
    defer { fixture.cleanup() }
    do {
        try fixture.host.start()
    } catch {
        check(false, "the host starts (\(error))")
        return
    }
    let client = fixture.client()
    do {
        try client.connect()
    } catch {
        check(false, "a client connects (\(error))")
        return
    }
    defer { client.close() }

    // 控制类方法进了方法表，但这个宿主没有控制后端：一律 UNAVAILABLE，说得清楚，不是「没有这个方法」
    for method in aiPhase2ControlMethods {
        do {
            _ = try client.call(method, params: [:])
            check(false, "\(method) is refused without a control backend")
        } catch AIIPCClient.Failure.host(let denial) {
            check(denial.code == .unavailable && denial.reason == "control_backend_not_attached",
                  "\(method) is UNAVAILABLE control_backend_not_attached (\(denial))")
        } catch {
            check(false, "\(method) is refused by the host, not by the transport (\(error))")
        }
    }
    check(client.isConnected, "refused control methods do not end the session")
    if let schema = try? client.call("schema") {
        check(schema["ceiling"].stringValue == "read-only", "a host without a control backend reports a read-only ceiling")
        check(schema["methods"].arrayValue?.count == AIIPC.methods.count, "its schema still lists the whole method table")
        check(schema["control"] == .null, "a read-only host does not advertise control limits")
    }
    if let policy = try? client.call("policy") {
        check(policy["ceiling"].stringValue == "read-only" && policy["methods"].arrayValue == AIIPC.methodNames.map(AIJSON.string),
              "its policy report keeps the read-only ceiling and names every method")
    }
    // 永久不存在的方法：物理底线没有因为方法表变大而松动
    do {
        _ = try client.call("estop_reset")
        check(false, "estop_reset never succeeds")
    } catch AIIPCClient.Failure.host(let denial) {
        check(denial.code == .methodNotFound, "estop_reset is still METHOD_NOT_FOUND on a host with the extended table")
    } catch {
        check(false, "estop_reset is refused by the host (\(error))")
    }

    // CLI 面对这样的宿主：控制类命令把宿主的原因原样带出来
    let onHost = ["--endpoint", fixture.endpoint.address, "--token-file", fixture.tokenFile]
    aiCLIFailure(AICLIRun(["enable", "--duration", "1"] + onHost), .unavailable, "control_backend_not_attached",
                 "enable on a host without control")
    aiCLIFailure(AICLIRun(["sim", "start"] + onHost), .unavailable, "control_backend_not_attached", "sim start on a host without control")
}
