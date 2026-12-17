import Foundation
import DSCore

// MARK: - AI CLI Phase 2 的纯内核部分（ADR-0023）
//
// 不碰套接字、不碰时钟：无头天花板与策略文件、两个被控对象的数学、run-step 的指标与请求校验、回环硬锁的判定。

func runAIPhase2KernelTests() {
    runTest("aiPhase2HeadlessCeiling", aiPhase2HeadlessCeilingTests)
    runTest("aiPhase2GuardrailIntersection", aiPhase2GuardrailIntersectionTests)
    runTest("aiPhase2PolicyFile", aiPhase2PolicyFileTests)
    runTest("aiPhase2SimPlant", aiPhase2SimPlantTests)
    runTest("aiPhase2RunStepMetrics", aiPhase2RunStepMetricsTests)
    runTest("aiPhase2RunStepRequest", aiPhase2RunStepRequestTests)
    runTest("aiPhase2LoopbackLock", aiPhase2LoopbackLockTests)
}

private let aiP2Loop = AIPolicyTarget.verify(configuredHost: "127.0.0.1", resolvedAddresses: ["127.0.0.1"], peerAddress: "127.0.0.1")
private let aiP2Real = AIPolicyTarget.verify(configuredHost: "10.0.0.5", resolvedAddresses: ["10.0.0.5"], peerAddress: "10.0.0.5")

extension Result {
    /// 成功时的值；失败为 nil。
    var aiP2Value: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    /// 失败时的错误；成功为 nil。
    var aiP2FailureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

private func aiP2Denial(_ policy: AIPolicy, _ action: AIAction) -> AIDenial? {
    if case .denied(let denial) = policy.evaluate(action) { return denial }
    return nil
}

// MARK: 无头天花板

func aiPhase2HeadlessCeilingTests() {
    check(aiP2Loop.verifiedLoopback && !aiP2Real.verifiedLoopback, "the two targets really are loopback and real")
    check(AIHeadlessCeiling.maximumLevel == .simOnly, "the headless ceiling is Sim-Only")
    for level in AIPermissionLevel.allCases {
        let name = AIHeadlessCeiling.name(for: level)
        check(!name.isEmpty && name == name.lowercased() && name.allSatisfy { $0.isLetter || $0 == "-" },
              "the ceiling name is a stable lower-case identifier (\(name))")
    }
    check(AIHeadlessCeiling.name(for: .simOnly) == "sim-only", "Sim-Only is spelled sim-only in schema and policy")

    // 写了更高的档位：按 Sim-Only 执行，护栏与 Sim-Only 的默认值取交集
    let full = AIHeadlessCeiling.clamp(.preset(.fullAccess))
    check(full.level == .simOnly, "a Full-Access policy runs as Sim-Only on a headless host")
    check(!AIHeadlessCeiling.isWithinCeiling(.preset(.fullAccess)) && AIHeadlessCeiling.isWithinCeiling(full),
          "isWithinCeiling tells the two apart")
    check(full.guardrails.allowedModes == [.teleop, .autonomous, .test],
          "Practice does not ride along with a lowered level (\(full.guardrails.allowedModes))")
    check(full == AIPolicyFile.headlessDefault, "a Full-Access policy collapses onto the headless default")
    let bench = AIHeadlessCeiling.clamp(.preset(.benchTuning))
    check(bench.level == .simOnly && bench.guardrails.maxEnableDurationSeconds == 5 && bench.guardrails.maxStickMagnitude == 0.25
          && bench.guardrails.allowedModes == [.teleop, .test]
          && bench.guardrails.nt4WritePrefixAllowlist == ["/SmartDashboard/", "/Tuning/"],
          "a person's tighter numbers survive the lowering of the level")
    let asking = AIHeadlessCeiling.clamp(.preset(.askBeforeAct))
    check(asking.level == .simOnly && asking.guardrails.allowedModes == [.teleop]
          && !asking.guardrails.allowVirtualInput && !asking.guardrails.allowNT4Write,
          "Ask-Before-Act keeps its own limits after the lowering")

    // 不高于天花板的档位原样通过
    for level in [AIPermissionLevel.off, .readOnly, .simOnly] {
        let clamped = AIHeadlessCeiling.clamp(.preset(level))
        check(clamped == .preset(level), "\(level.rawValue) passes through the ceiling unchanged")
    }

    // 三项高危开关在任何无头策略下都是关的，档位最高到 Sim-Only
    for level in AIPermissionLevel.allCases {
        var loose = AIPolicy.preset(level)
        loose.guardrails.allowRealRobot = true
        loose.guardrails.allowRestartRobotCode = true
        loose.guardrails.allowRebootRoboRIO = true
        let clamped = AIHeadlessCeiling.clamp(loose)
        check(clamped.level <= .simOnly, "\(level.rawValue) never ends above Sim-Only")
        check(!clamped.guardrails.allowRealRobot && !clamped.guardrails.allowRestartRobotCode
              && !clamped.guardrails.allowRebootRoboRIO,
              "\(level.rawValue): a policy file cannot switch on a real robot or either maintenance action")
        // 档位够不着的先报档位；档位够的报这一项护栏。总之都是 DENIED_BY_POLICY
        let expected = level >= .simOnly ? "restart_robot_code_not_allowed" : (level == .off ? "ai_interface_off" : "level_is_read_only")
        check(aiP2Denial(clamped, .restartRobotCode(target: aiP2Loop))?.reason == expected
              && aiP2Denial(clamped, .rebootRoboRIO(target: aiP2Loop))?.code == .deniedByPolicy,
              "\(level.rawValue): the maintenance actions stay refused on loopback")
        check(AIHeadlessCeiling.clamp(clamped) == clamped, "\(level.rawValue): clamping twice changes nothing more")
    }

    // 钳过的策略：回环仿真器上能控制，真机一律不行
    check(full.evaluate(.enable(mode: .teleop, target: aiP2Loop, duration: 10)).isAllowed
          && full.evaluate(.virtualInput(target: aiP2Loop)).isAllowed
          && full.evaluate(.nt4Write(topic: "/Anything/X", target: aiP2Loop)).isAllowed,
          "the clamped policy controls a loopback simulator")
    check(aiP2Denial(full, .enable(mode: .teleop, target: aiP2Real, duration: 1))
          == AIDenial(code: .deniedByPolicy, reason: "sim_only_forces_loopback", missing: "simOnly"),
          "a real robot stays refused even though the file said Full-Access")
    check(aiP2Denial(full, .practice(target: aiP2Loop))
          == AIDenial(code: .deniedByPolicy, reason: "mode_not_allowed", missing: "allowedModes.practice"),
          "Practice is not in the Sim-Only default")
}

func aiPhase2GuardrailIntersectionTests() {
    var a = AIGuardrails()
    a.maxEnableDurationSeconds = 300
    a.leaseIntervalSeconds = 2
    a.maxStickMagnitude = 1
    a.allowedModes = [.teleop, .autonomous]
    a.allowVirtualInput = true
    a.allowNT4Write = true
    a.nt4WritePrefixAllowlist = ["/Tuning/", "/SmartDashboard/"]
    a.requirePerEnableApproval = false
    a.idleRevokeSeconds = 600
    var b = AIGuardrails()
    b.maxEnableDurationSeconds = 5
    b.leaseIntervalSeconds = 0.5
    b.maxStickMagnitude = 0.25
    b.allowedModes = [.teleop, .test]
    b.allowVirtualInput = false
    b.allowNT4Write = true
    b.nt4WritePrefixAllowlist = ["/Tuning/kP", "/SmartDashboard/"]
    b.requirePerEnableApproval = true
    b.idleRevokeSeconds = 30

    let both = AIGuardrails.intersecting(a, b)
    check(both.maxEnableDurationSeconds == 5 && both.leaseIntervalSeconds == 0.5 && both.maxStickMagnitude == 0.25,
          "numbers take the smaller one")
    check(both.allowedModes == [.teleop], "mode allowlists intersect")
    check(!both.allowVirtualInput && both.allowNT4Write && both.requirePerEnableApproval && both.idleRevokeSeconds == 30,
          "permissions are and-ed, requirements are or-ed")
    check(both.nt4WritePrefixAllowlist == ["/SmartDashboard/", "/Tuning/kP"],
          "topic prefixes keep only what both lists let through (\(both.nt4WritePrefixAllowlist))")
    check(AIGuardrails.intersecting(a, b) == AIGuardrails.intersecting(b, a), "the intersection does not depend on order")

    // 白名单一边留空等于不限主题：交集就是另一边
    var unrestricted = b
    unrestricted.nt4WritePrefixAllowlist = []
    check(AIGuardrails.intersecting(a, unrestricted).nt4WritePrefixAllowlist == ["/SmartDashboard/", "/Tuning/"]
          && AIGuardrails.intersecting(unrestricted, a).nt4WritePrefixAllowlist == ["/SmartDashboard/", "/Tuning/"],
          "an empty allowlist means every topic")
    // 两边都点名又没有公共主题：没有清单能表达「什么都不许写」，直接关掉写入
    var other = b
    other.nt4WritePrefixAllowlist = ["/LiveWindow/"]
    let disjoint = AIGuardrails.intersecting(a, other)
    check(!disjoint.allowNT4Write && disjoint.nt4WritePrefixAllowlist.isEmpty,
          "allowlists with no topic in common switch NetworkTables writes off")
    // 互为前缀的两个前缀：公共主题是较长的那个
    var nested = b
    nested.nt4WritePrefixAllowlist = ["/Tuning/kP", "/Other/"]
    check(AIGuardrails.intersecting(a, nested).nt4WritePrefixAllowlist == ["/Tuning/kP"],
          "a prefix and its sub-prefix share exactly the sub-prefix")
}

// MARK: 人工策略文件

func aiPhase2PolicyFileTests() {
    let directory = aiTempDirectory("policy-file")
    defer { try? FileManager.default.removeItem(at: directory) }
    func write(_ name: String, _ text: String) -> String {
        let path = directory.appendingPathComponent(name).path
        check((try? Data(text.utf8).write(to: URL(fileURLWithPath: path))) != nil, "\(name) is written")
        return path
    }

    // 没有文件：无头默认值
    let none = AIPolicyFile.load(path: nil)
    check(none.source == .default && none.defect == nil && none.policy.level == .simOnly
          && none.policy == AIPolicyFile.headlessDefault, "no path gives the headless default")
    check(AIPolicyFile.load(path: "") == none, "an empty path is the same as no path")
    check(AIPolicyFile.load(path: directory.appendingPathComponent("missing.json").path) == none,
          "a path that has no file yet is the headless default")
    check(none.policy.evaluate(.enable(mode: .teleop, target: aiP2Loop, duration: 10)).isAllowed, "the default controls loopback")

    // 一份写得对的文件
    let same = AIPolicyFile.load(path: write("same.json", #"{"level":"simOnly"}"#))
    check(same.source == .file && same.defect == nil && same.policy == none.policy, "a bare level is that level's defaults")
    let higher = AIPolicyFile.load(path: write("higher.json", #"{"level":"fullAccess","guardrails":{"allowRealRobot":true}}"#))
    check(higher.source == .file && higher.policy.level == .simOnly && higher.policy == AIPolicyFile.headlessDefault,
          "a higher level with the real-robot switch on still runs as the headless default")
    let lower = AIPolicyFile.load(path: write("lower.json", #"{"level":"readOnly"}"#))
    check(lower.policy.level == .readOnly && aiP2Denial(lower.policy, .enable(mode: .teleop, target: aiP2Loop, duration: 1)) != nil,
          "a person can go below the ceiling")

    // 收紧照办
    let tight = AIPolicyFile.load(path: write("tight.json", """
        {"level":"simOnly","guardrails":{"maxEnableDurationSeconds":10,"allowedModes":["teleop"],
         "nt4WritePrefixAllowlist":["/Tuning/"],"allowVirtualInput":false}}
        """))
    check(tight.source == .file && tight.policy.guardrails.maxEnableDurationSeconds == 10
          && tight.policy.guardrails.allowedModes == [.teleop] && !tight.policy.guardrails.allowVirtualInput,
          "the file's numbers are honoured")
    check(aiP2Denial(tight.policy, .enable(mode: .teleop, target: aiP2Loop, duration: 11))?.reason == "enable_duration_exceeds_limit"
          && tight.policy.evaluate(.enable(mode: .teleop, target: aiP2Loop, duration: 10)).isAllowed,
          "the shorter enable limit is enforced")
    check(aiP2Denial(tight.policy, .enable(mode: .autonomous, target: aiP2Loop, duration: 5))?.missing == "allowedModes.autonomous",
          "the narrower mode allowlist is enforced")
    check(aiP2Denial(tight.policy, .nt4Write(topic: "/SmartDashboard/x", target: aiP2Loop))?.reason == "nt4_topic_prefix_not_allowed"
          && tight.policy.evaluate(.nt4Write(topic: "/Tuning/kP", target: aiP2Loop)).isAllowed,
          "the topic allowlist is enforced")
    check(aiP2Denial(tight.policy, .virtualInput(target: aiP2Loop))?.reason == "virtual_input_not_allowed",
          "switching virtual input off is honoured")

    // 人可以在 Sim-Only 这一档点名放开 Practice：它只是「自动 → 手控」的一段时序，目标仍是回环
    let practice = AIPolicyFile.load(path: write("practice.json", #"{"level":"simOnly","guardrails":{"allowedModes":["teleop","autonomous","test","practice"]}}"#))
    check(practice.source == .file && practice.policy.evaluate(.practice(target: aiP2Loop)).isAllowed
          && aiP2Denial(practice.policy, .practice(target: aiP2Real)) != nil,
          "a person may add Practice to Sim-Only; a real robot is still out of reach")

    // 写得不对：按只读运行，并说明是哪里不对
    let tooLong = String(repeating: " ", count: Int(AIPolicyFile.maximumFileBytes) + 1)
    let broken: [(String, String, String)] = [
        ("empty.json", "", "policy_file_empty_or_unreadable"),
        ("large.json", tooLong, "policy_file_too_large"),
        ("json.json", "{not json", "policy_file_invalid_json"),
        ("array.json", "[1]", "policy_file_not_an_object"),
        ("levelless.json", #"{"guardrails":{}}"#, "policy_file_level_required"),
        ("level.json", #"{"level":"owner"}"#, "policy_file_invalid_level"),
        ("key.json", #"{"level":"simOnly","bogus":1}"#, "policy_file_unknown_key_bogus"),
        ("guards.json", #"{"level":"simOnly","guardrails":[]}"#, "policy_file_invalid_guardrails"),
        ("guard.json", #"{"level":"simOnly","guardrails":{"maxEnable":5}}"#, "policy_file_unknown_guardrail_maxEnable"),
        ("range.json", #"{"level":"simOnly","guardrails":{"maxEnableDurationSeconds":3601}}"#,
         "policy_file_out_of_range_maxEnableDurationSeconds"),
        ("type.json", #"{"level":"simOnly","guardrails":{"allowVirtualInput":"yes"}}"#, "policy_file_invalid_allowVirtualInput"),
        ("modes.json", #"{"level":"simOnly","guardrails":{"allowedModes":["teleop","demo"]}}"#, "policy_file_invalid_allowedModes"),
        ("prefix.json", #"{"level":"simOnly","guardrails":{"nt4WritePrefixAllowlist":["/Tuning/",""]}}"#,
         "policy_file_invalid_nt4WritePrefixAllowlist"),
        ("newline-prefix.json", #"{"level":"simOnly","guardrails":{"nt4WritePrefixAllowlist":["\n"]}}"#,
         "policy_file_invalid_nt4WritePrefixAllowlist"),
    ]
    for (name, text, defect) in broken {
        let loaded = AIPolicyFile.load(path: write(name, text))
        check(loaded.source == .failedClosed && loaded.defect == defect && loaded.policy == AIPolicyFile.failedClosed
              && loaded.policy.level == .readOnly,
              "\(name) fails closed as \(defect) (got \(loaded.source.rawValue) \(loaded.defect ?? "nil"))")
    }
    // 路径上是别的东西
    let folder = AIPolicyFile.load(path: directory.path)
    check(folder.source == .failedClosed && folder.defect == "policy_file_not_regular", "a directory is not a policy file")
    #if !os(Windows)
    let real = write("real.json", #"{"level":"simOnly"}"#)
    let link = directory.appendingPathComponent("link.json").path
    if (try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)) != nil {
        let followed = AIPolicyFile.load(path: link)
        check(followed.source == .failedClosed && followed.defect == "policy_file_is_symbolic_link",
              "a policy file behind a symbolic link is refused")
    } else {
        check(false, "the symbolic link for the policy-file case is created")
    }
    #endif
    check(AIPolicyFile.failedClosed.level == .readOnly
          && aiP2Denial(AIPolicyFile.failedClosed, .enable(mode: .teleop, target: aiP2Loop, duration: 1)) != nil
          && AIPolicyFile.failedClosed.evaluate(.read(.status)).isAllowed,
          "failed closed means read-only: still allowed to look, never to control")

    // 解析只认认识的那几项，任何一项写错都整体拒绝
    check(AIPolicyFile.decode(Data("{\"level\":\"simOnly\"}".utf8)).aiP2Value?.level == .simOnly, "decode takes bytes")
    let undecodable: [(String, String)] = [
        ("[]", "policy_file_not_an_object"),
        ("{\"level\":5}", "policy_file_level_required"),
        ("{\"level\":\"simOnly\",\"guardrails\":{\"leaseIntervalSeconds\":0.001}}", "policy_file_out_of_range_leaseIntervalSeconds"),
        ("{\"level\":\"simOnly\",\"guardrails\":{\"maxStickMagnitude\":2}}", "policy_file_out_of_range_maxStickMagnitude"),
        ("{\"level\":\"simOnly\",\"guardrails\":{\"idleRevokeSeconds\":0}}", "policy_file_out_of_range_idleRevokeSeconds"),
        ("{\"level\":\"simOnly\",\"guardrails\":{\"allowNT4Write\":1}}", "policy_file_invalid_allowNT4Write"),
        ("{\"level\":\"simOnly\",\"guardrails\":{\"nt4WritePrefixAllowlist\":\"/Tuning/\"}}",
         "policy_file_invalid_nt4WritePrefixAllowlist"),
        ("{\"level\":\"simOnly\",\"guardrails\":{\"maxEnableDurationSeconds\":-1}}", "policy_file_out_of_range_maxEnableDurationSeconds"),
        ("{\"level\":\"simOnly\",\"guardrails\":{\"nt4WritePrefixAllowlist\":\"/Tuning/\"}}", "policy_file_invalid_nt4WritePrefixAllowlist"),
    ]
    for (text, defect) in undecodable {
        if case .failure(let failure) = AIPolicyFile.decode(Data(text.utf8)) {
            check(failure.reason == defect, "\(text) fails as \(defect) (got \(failure.reason))")
        } else {
            check(false, "\(text) is refused")
        }
    }

    // 默认位置：环境变量点名，或在应用数据目录下
    let home = aiTempDirectory("policy-home")
    defer { try? FileManager.default.removeItem(at: home) }
    let named = AIPolicyFile.defaultPath(environment: { key in
        [AIPolicyFile.pathEnvironment: "/somewhere/elsewhere.json",
         AppSupportDirectory.overrideEnvironmentKey: home.path][key]
    })
    check(named == "/somewhere/elsewhere.json", "the policy-file environment variable names the path")
    let fallback = AIPolicyFile.defaultPath(environment: { key in
        key == AppSupportDirectory.overrideEnvironmentKey ? home.path : nil
    })
    check(fallback == home.appendingPathComponent(AppSupportDirectory.name).appendingPathComponent(AIPolicyFile.fileName).path,
          "without the variable the file lives next to the logs (\(fallback))")
    let blank = AIPolicyFile.defaultPath(environment: { key in
        key == AIPolicyFile.pathEnvironment ? "" : (key == AppSupportDirectory.overrideEnvironmentKey ? home.path : nil)
    })
    check(blank == fallback, "an empty variable counts as not set")

    // 文件里写进去的每一项护栏都读得回来，键名与 AIGuardrails.json 一一对应
    let decoded = AIPolicyFile.decode(Data(#"{"level":"simOnly","guardrails":{"maxEnableDurationSeconds":42,"leaseIntervalSeconds":0.5,"maxStickMagnitude":0.5,"allowedModes":["test"],"allowVirtualInput":false,"allowNT4Write":true,"nt4WritePrefixAllowlist":["/Tuning/","/limelight"],"requirePerEnableApproval":true,"idleRevokeSeconds":120}}"#.utf8))
    if case .success(let policy) = decoded {
        let g = policy.guardrails
        check(g.maxEnableDurationSeconds == 42 && g.leaseIntervalSeconds == 0.5 && g.maxStickMagnitude == 0.5
              && g.allowedModes == [.test] && !g.allowVirtualInput && g.allowNT4Write
              && g.nt4WritePrefixAllowlist == ["/Tuning/", "/limelight"] && g.requirePerEnableApproval
              && g.idleRevokeSeconds == 120,
              "every guardrail the file names is read back")
    } else {
        check(false, "a file naming every guardrail decodes")
    }
    let keys = Set(AIPolicyFile.guardrailKeys)
    check(keys == Set((AIGuardrails().json.objectValue ?? [:]).keys), "the file's guardrail keys match AIGuardrails.json")
    check(AIPolicyFile.decode(Data("{\"level\":\"simOnly\"}".utf8)).aiP2Value?.guardrails == AIGuardrails.preset(for: .simOnly),
          "a file that names no guardrail gets the level's defaults")
}

// MARK: 被控对象

private func aiP2Near(_ value: Double, _ target: Double, _ tolerance: Double) -> Bool {
    abs(value - target) <= tolerance
}

/// 跑一段视觉被控对象，把有了估计之后的各项误差收起来。
private func aiP2VisionRun(depth: Int, exposure: Double = 10, load: Double = 0.2, speed: Double = 0.8, seed: UInt64 = 1,
                           ticks: Int = 400) -> (latency: [Double], estimate: [Double], tracking: [Double],
                                                captured: Int64, dropped: Int64, fps: Double, x: [Double]) {
    var model = AISimTuningModel(kind: .vision, seed: seed)
    _ = model.write(topic: AISimTopics.queueDepth, NT4Server.NT4Value.int(Int64(depth)))
    _ = model.write(topic: AISimTopics.exposureMs, .double(exposure))
    _ = model.write(topic: AISimTopics.cpuLoad, .double(load))
    _ = model.write(topic: AISimTopics.targetSpeed, .double(speed))
    var latency: [Double] = [], estimate: [Double] = [], tracking: [Double] = [], x: [Double] = []
    for _ in 0..<ticks {
        model.step(enabled: true, teleop: true, axis0: 0)
        guard model.vision.hasEstimate else { continue }
        latency.append(model.vision.estimate.latencyMs)
        estimate.append(model.vision.estimateError)
        tracking.append(model.vision.trackingError)
        x.append(model.vision.estimate.x)
    }
    let fps = model.values().first { $0.topic == AISimTopics.fps }?.value
    var frameRate = 0.0
    if case .double(let rate)? = fps { frameRate = rate }
    return (latency, estimate, tracking, model.vision.framesCaptured, model.vision.droppedFrames, frameRate, x)
}

private func aiP2Mean(_ values: [Double]) -> Double {
    values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
}

func aiPhase2SimPlantTests() {
    // 伪随机数：splitmix64 的已知输出，三个平台逐位相同
    var golden = AISimRandom(seed: 1)
    check(golden.next() == 0x910a2dec89025cc1 && golden.next() == 0xbeeb8da1658eec67 && golden.next() == 0xf893a2eefb32555e,
          "splitmix64 with seed 1 gives the published sequence")
    var other = AISimRandom(seed: 42)
    check(other.next() == 0xbdd732262feb6e95 && other.next() == 0x28efe333b266f103 && other.next() == 0x47526757130f9f52,
          "splitmix64 with seed 42 gives the published sequence")
    var zero = AISimRandom(seed: 0)
    check(zero.next() == 0xe220a8397b1dcdaf, "seed 0 is a valid seed, not a special case")
    var units = AISimRandom(seed: 7)
    var stays = true
    for _ in 0..<1_000 { let value = units.unit(); stays = stays && value >= 0 && value < 1 }
    check(stays, "unit() stays inside [0, 1)")
    var normal = AISimRandom(seed: 7)
    var sum = 0.0, square = 0.0
    let count = 20_000
    for _ in 0..<count { let value = normal.normal(); sum += value; square += value * value }
    let mean = sum / Double(count), deviation = (square / Double(count) - mean * mean).squareRoot()
    check(aiP2Near(mean, 0, 0.03) && aiP2Near(deviation, 1, 0.03), "normal() is standard normal (\(mean), \(deviation))")

    // PID：同一种子同一串输入得到同一条曲线；种子不同曲线不同
    func pidTrace(seed: UInt64, kI: Double = 0) -> [Double] {
        var model = AISimTuningModel(kind: .pid, seed: seed)
        _ = model.write(topic: AISimTopics.ki, .double(kI))
        _ = model.write(topic: AISimTopics.setpoint, .double(1))
        var trace: [Double] = []
        for _ in 0..<300 {
            model.step(enabled: true, teleop: true, axis0: 0)
            trace.append(model.pid.measurement)
        }
        return trace
    }
    let first = pidTrace(seed: 42), again = pidTrace(seed: 42), different = pidTrace(seed: 43)
    check(first == again, "the same seed and inputs give a bitwise-identical curve")
    check(first != different, "another seed gives another noise sequence")
    check(AISimTuningModel.initialGains == AISimPIDPlant.Gains(kP: 1, kI: 0, kD: 0), "the model starts proportional-only")

    // PID：没有噪声时曲线与一阶闭环的解析解逐拍对上
    var random = AISimRandom(seed: 1)
    let decay = 1 - exp(-AISimPIDPlant.dt / AISimPIDPlant().config.timeConstant)
    func noiseFree(_ gains: AISimPIDPlant.Gains, setpoint: Double) -> AISimPIDPlant {
        var made = AISimPIDPlant()
        made.config.measurementNoise = 0
        made.gains = gains
        made.setpoint = setpoint
        return made
    }
    // 增益小、输出不饱和时，曲线与一阶闭环的解析解逐拍对上
    var linear = noiseFree(AISimPIDPlant.Gains(kP: 0.5), setpoint: 1)
    let pole = 1 - (1 + linear.gains.kP) * decay
    let settled = AISimPIDPlant.proportionalSteadyState(kP: 0.5, setpoint: 1, plantGain: 1)
    var analytic = true
    var withinLimit = true
    for tick in 1...200 {
        linear.step(enabled: true, teleop: true, axis0: 0, random: &random)
        withinLimit = withinLimit && linear.output == 0.5 * linear.error
        if [1, 2, 10, 50, 200].contains(tick) {
            analytic = analytic && aiP2Near(linear.measurement, settled * (1 - pow(pole, Double(tick))), 1e-12)
        }
    }
    check(withinLimit && analytic && aiP2Near(settled, 1.0 / 3.0, 1e-12),
          "an unsaturated step response matches y(n) = kP·r/(1+kP) · (1 − aⁿ), a = 1 − (1+kP)(1 − e^(−dt/τ))")

    // 增益大了输出会顶到执行器上限：只有比例项时稳态仍然差一截
    var plant = noiseFree(AISimPIDPlant.Gains(kP: 2), setpoint: 1)
    plant.step(enabled: true, teleop: true, axis0: 0, random: &random)
    check(plant.output == 1 && plant.error == 1, "the controller output saturates at ±1 (\(plant.output))")
    var proportional = true
    for tick in 1...400 {
        plant.step(enabled: true, teleop: true, axis0: 0, random: &random)
        if tick == 400 {
            proportional = aiP2Near(plant.measurement, AISimPIDPlant.proportionalSteadyState(kP: 2, setpoint: 1, plantGain: 1), 1e-9)
        }
    }
    check(proportional, "proportional control settles at kP·r/(1+kP), a third short of the setpoint (\(plant.measurement))")

    // PID：积分消掉静差，增益大了会超调
    // 积分消掉静差；增益大了会超调——调参要看的两件事都在
    var tracked = noiseFree(AISimPIDPlant.Gains(kP: 2, kI: 30), setpoint: 1)
    var peak = 0.0
    for _ in 0..<400 {
        tracked.step(enabled: true, teleop: true, axis0: 0, random: &random)
        peak = max(peak, tracked.measurement)
    }
    check(aiP2Near(tracked.measurement, 1, 1e-9), "an integral term removes the steady-state error (\(tracked.measurement))")
    check(peak <= 1 + 1e-9, "chasing a setpoint of 1 the integral sits at its own limit, so there is nothing to overshoot with (\(peak))")
    var integral = noiseFree(AISimPIDPlant.Gains(kP: 2, kI: 30), setpoint: 0.5)
    peak = 0
    var limited = true
    for _ in 0..<400 {
        integral.step(enabled: true, teleop: true, axis0: 0, random: &random)
        peak = max(peak, integral.measurement)
        limited = limited && abs(integral.integral) <= integral.config.integralLimit + 1e-12
    }
    check(aiP2Near(integral.measurement, 0.5, 1e-9) && peak > 0.525,
          "a setpoint the integral has room for is reached with a visible overshoot (\(peak))")
    check(limited, "the integral term is anti-windup limited")

    // PID：失能时代码不跑，输出为 0，机构按同一时间常数滑行回零
    var coasting = true
    for _ in 0..<50 { plant.step(enabled: false, teleop: true, axis0: 0.8, random: &random) }
    for _ in 0..<5 {
        let before = plant.measurement
        plant.step(enabled: false, teleop: true, axis0: 0.8, random: &random)
        coasting = coasting && aiP2Near(plant.measurement / before, 1 - decay, 1e-12)
    }
    check(coasting && plant.output == 0 && plant.error == 0 && plant.axis == 0 && plant.integral == 0,
          "disabled: the controller is idle and the mechanism coasts down on its own")
    var full = AISimPIDPlant()
    full.config.measurementNoise = 0
    full.gains.kP = 0
    full.step(enabled: true, teleop: true, axis0: 0.5, random: &random)
    check(full.axis == 0.5, "in teleop the joystick axis reaches the simulated robot code")
    check(aiP2Near(full.measurement, 0.5 * full.config.inputGain * decay, 1e-12), "the axis is a disturbance on the mechanism input")
    full.step(enabled: true, teleop: false, axis0: 0.5, random: &random)
    check(full.axis == 0, "outside teleop the axis is ignored")

    // PID：参数表只收类型对、范围对的值
    var model = AISimTuningModel(kind: .pid, seed: 1)
    check(model.write(topic: AISimTopics.kp, .double(3.5)) && model.pid.gains.kP == 3.5, "kP takes a double")
    check(model.write(topic: AISimTopics.ki, .int(4)) && model.pid.gains.kI == 4, "kI takes a whole number")
    check(!model.write(topic: AISimTopics.kp, .double(-1)) && model.pid.gains.kP == 3.5, "a negative gain is not accepted")
    check(!model.write(topic: AISimTopics.kp, .double(101)), "gains have an upper bound")
    check(!model.write(topic: AISimTopics.kp, .string("3")), "a gain does not take a string")
    check(!model.write(topic: AISimTopics.setpoint, .double(2.5)) && model.pid.setpoint == 0, "the setpoint has a range")
    check(model.write(topic: AISimTopics.setpoint, .double(-2)) && model.pid.setpoint == -2, "the range is symmetric")
    check(!model.write(topic: AISimTopics.measurement, .double(1)), "a published signal is not a parameter")
    check(!model.write(topic: AISimTopics.queueDepth, .int(2)), "a vision parameter does not exist in the PID model")
    check(model.write(topic: AISimTopics.kp, .int(5)) && model.pid.gains.kP == 5, "an integer is accepted where a double is expected")

    // 视觉：缓冲越深延迟越大，帧率跟着曝光走，负载高了丢帧
    let shallow = aiP2VisionRun(depth: 1)
    let medium = aiP2VisionRun(depth: 4)
    let deep = aiP2VisionRun(depth: 8)
    check(!shallow.latency.isEmpty && aiP2Mean(shallow.latency) < 20
          && aiP2Mean(medium.latency) > aiP2Mean(shallow.latency)
          && aiP2Mean(deep.latency) > aiP2Mean(medium.latency) && aiP2Mean(deep.latency) >= 116,
          "queue depth adds latency (\(aiP2Mean(shallow.latency)), \(aiP2Mean(medium.latency)), \(aiP2Mean(deep.latency)) ms)")
    check(aiP2Near(shallow.fps, 60, 0.01), "at a short exposure the camera runs at its frame-rate limit (\(shallow.fps))")
    let slow = aiP2VisionRun(depth: 1, exposure: 30, ticks: 50)
    check(aiP2Near(slow.fps, 1 / 0.035, 0.01), "a long exposure plus read-out slows the camera (\(slow.fps))")
    check(slow.dropped == 0, "a low load drops no frame")
    let flooded = aiP2VisionRun(depth: 1, load: 1, ticks: 400)
    check(flooded.captured == 0 && flooded.dropped >= 400 && flooded.latency.isEmpty,
          "a saturated CPU drops every frame (\(flooded.dropped) dropped, \(flooded.captured) captured)")
    let half = aiP2VisionRun(depth: 1, load: 0.75, ticks: 400)
    let ratio = Double(half.dropped) / Double(max(1, half.dropped + half.captured))
    check(ratio > 0.35 && ratio < 0.65, "a load halfway past the threshold drops about half the frames (\(ratio))")

    // 视觉排查的两件事分得开：延迟加大只推高跟踪误差，估计误差（噪声与模糊）不变
    let meanEstimate = aiP2Mean(shallow.estimate), meanTracking = aiP2Mean(shallow.tracking)
    let deepEstimate = aiP2Mean(deep.estimate), deepTracking = aiP2Mean(deep.tracking)
    check(deepTracking > 2 * meanTracking && deepTracking > 0.05,
          "a deeper buffer shows up as tracking error (\(meanTracking) → \(deepTracking))")
    check(deepEstimate > 0.5 * meanEstimate && deepEstimate < 1.5 * meanEstimate,
          "the estimate error stays where it was (\(meanEstimate) → \(deepEstimate))")
    let still = aiP2VisionRun(depth: 1, speed: 0)
    check(aiP2Mean(still.tracking) <= aiP2Mean(still.estimate) + 1e-9,
          "a target that stands still has no lag to measure")

    // 视觉：同一种子逐帧可复现，丢帧也是确定性的
    let left = aiP2VisionRun(depth: 3, load: 0.9, seed: 9, ticks: 300)
    let right = aiP2VisionRun(depth: 3, load: 0.9, seed: 9, ticks: 300)
    check(left.x == right.x && left.captured == right.captured && left.dropped == right.dropped && left.dropped > 20,
          "the same seed gives the same frames and the same drops (\(left.captured) captured, \(left.dropped) dropped)")
    let reseeded = aiP2VisionRun(depth: 3, load: 0.9, seed: 10, ticks: 300)
    check(reseeded.captured != left.captured || reseeded.x.last != left.x.last, "another seed gives another run")
    let saturated = aiP2VisionRun(depth: 8, load: 1, ticks: 100)
    check(saturated.dropped > 100, "a deep buffer does not rescue a saturated CPU (\(saturated.dropped) dropped)")

    // 主题表：每个被控对象的全部主题各有一行，类型对得上
    for kind in AISimPlantKind.allCases {
        let table = AISimTuningModel.topicTypes(kind: kind)
        let names = AISimTopics.all(for: kind)
        check(table.map { $0.topic } == names, "\(kind.rawValue): the typed table covers every topic in order")
        var model = AISimTuningModel(kind: kind, seed: 1)
        model.step(enabled: true, teleop: true, axis0: 0)
        let published = model.values()
        check(published.map { $0.topic } == names, "\(kind.rawValue): every topic is published, in the same order")
        var typesAgree = true
        for (topic, type) in table {
            guard let value = published.first(where: { $0.topic == topic })?.value else { typesAgree = false; continue }
            let actual: String
            switch value {
            case .double: actual = "double"
            case .int: actual = "int"
            default: actual = "other"
            }
            typesAgree = typesAgree && actual == type
        }
        check(typesAgree, "\(kind.rawValue): published values match their announced types")
        check(AISimTuningModel.declaredType(of: AISimTopics.frameCount) == "int"
              && AISimTuningModel.declaredType(of: AISimTopics.droppedFrames) == "int"
              && AISimTuningModel.declaredType(of: AISimTopics.latencyMs) == "double"
              && AISimTuningModel.declaredType(of: AISimTopics.queueDepth) == "int",
          "the queue depth and the two counters are the only ints")
        check(AISimPlantKind.allCases.allSatisfy { !AISimTopics.all(for: $0).isEmpty && !$0.summary.isEmpty },
              "every plant has topics and a one-line description")
    }
    check(!AISimPlantKind.allCases.map { $0.rawValue }.contains("real"), "there is no real-robot plant")
}

// MARK: run-step 的指标

func aiPhase2RunStepMetricsTests() {
    let tick = AIRunStep.tickSeconds
    check(tick == 0.02 && Int((1 / tick).rounded()) == 50, "the control rate is 50 Hz")

    // 一阶系统的阶跃响应：上升时间、调整时间与解析解差不过一拍
    let times = (0...250).map { Double($0) * tick }
    let response = times.map { 1 - exp(-$0 / 0.2) }
    let rise = AIRunStepMetrics.stepResponse(times: times, values: response, setpoint: 1)
    check(rise["available"].boolValue == true && rise["samples"].intValue == 251, "the step response is available")
    check(rise["riseTimeS"].doubleValue.map { aiP2Near($0, 0.2 * log(9), tick) } == true,
          "rise time is 10 % to 90 %: τ·ln 9 (\(rise["riseTimeS"].doubleValue ?? -1))")
    check(rise["timeTo90PercentS"].doubleValue.map { aiP2Near($0, 0.2 * log(10), tick) } == true,
          "time to 90 % matches τ·ln 10 (\(rise["timeTo90PercentS"].doubleValue ?? -1))")
    check(rise["peak"].doubleValue == 1 && rise["overshootPercent"].doubleValue == 0 && rise["peakTimeS"].doubleValue == 5,
          "an overdamped response has no overshoot")
    check(rise["settlingTimeS"].doubleValue == 0.8, "settling is the first sample inside the ±2 % band for good (0.8)")
    check(rise["steadyStateWindowS"].doubleValue == 1, "the steady-state window is capped at one second")
    check((rise["steadyStateError"].doubleValue ?? 1) == 0 && (rise["steadyStateErrorAbs"].doubleValue ?? 1) == 0,
          "a first-order plant settles exactly on the setpoint")
    check(rise["initialValue"].doubleValue == 0 && rise["finalValue"].doubleValue == 1 && rise["stepSize"].doubleValue == 1
          && rise["setpoint"].doubleValue == 1, "the endpoints and the step size are reported")

    // 只有比例项：到不了设定值，也就没有上升时间可言
    let pole = 1 - 2 * (1 - exp(-tick / 0.25))
    let proportional = times.map { 0.5 * (1 - pow(pole, $0 / tick)) }
    let lagging = AIRunStepMetrics.stepResponse(times: times, values: proportional, setpoint: 1)
    check(lagging["riseTimeS"] == .null && lagging["timeTo90PercentS"] == .null, "a response that stops at 50 % never rises")
    check(lagging["steadyStateError"].doubleValue == -0.5 && lagging["overshootPercent"].doubleValue == 0
          && lagging["peak"].doubleValue.map { aiP2Near($0, 0.5, 1e-6) } == true,
          "the steady-state error is reported as a signed number")

    // 手写的超调曲线：峰值、超调、调整时间、稳态窗口
    let bumpyTimes = (0..<8).map { Double($0) * tick }
    let bumpy: [Double?] = [0, 0.5, 1.2, 1.1, 1.015, 1.0, 0.99, 1.0]
    let under = AIRunStepMetrics.stepResponse(times: bumpyTimes, values: bumpy, setpoint: 1)
    check(under["peak"].doubleValue == 1.2 && under["overshootPercent"].doubleValue == 20 && under["peakTimeS"].doubleValue == 0.04,
          "peak and overshoot are read off the curve")
    check(under["settlingTimeS"].doubleValue == 0.08, "settling waits for the last sample outside the band")
    check(aiP2Near(under["steadyStateWindowS"].doubleValue ?? 0, 0.028, 1e-12)
          && aiP2Near(under["steadyStateError"].doubleValue ?? 1, -0.005, 1e-9)
          && aiP2Near(under["steadyStateErrorAbs"].doubleValue ?? 1, 0.005, 1e-9),
          "the steady state is the mean of the last fifth of the run")

    // 下调的阶跃：峰值看谷值
    let falling = times.map { -(1 - exp(-$0 / 0.2)) }
    let down = AIRunStepMetrics.stepResponse(times: times, values: falling, setpoint: -1)
    check(down["peak"].doubleValue == -1 && down["overshootPercent"].doubleValue == 0
          && down["riseTimeS"].doubleValue.map { aiP2Near($0, 0.2 * log(9), tick) } == true,
          "a step down is measured against its own direction")
    let dip: [Double?] = [0, -0.5, -1.2, -1.1, -1.015, -1.0]
    let dipped = AIRunStepMetrics.stepResponse(times: (0..<6).map { Double($0) * tick }, values: dip, setpoint: -1)
    check(dipped["peak"].doubleValue == -1.2 && dipped["overshootPercent"].doubleValue == 20
          && dipped["settlingTimeS"].doubleValue == 0.08, "overshoot below the setpoint counts too")

    // 边界：没有阶跃、没有样本、样本里有空洞
    let flat = AIRunStepMetrics.stepResponse(times: bumpyTimes, values: [1, 1, 1, 1, 1, 1, 1, 1], setpoint: 1)
    check(flat["available"].boolValue == true && flat["reason"].stringValue == "zero_step", "a zero step says so")
    let empty = AIRunStepMetrics.stepResponse(times: [], values: [], setpoint: 1)
    check(empty["available"].boolValue == false && empty["reason"].stringValue == "no_samples", "no samples, no metrics")
    let holes = AIRunStepMetrics.stepResponse(times: [0, 0.02, 0.04, 0.06], values: [nil, 1, nil, 3], setpoint: 3)
    check(holes["samples"].intValue == 2 && holes["riseTimeS"].doubleValue == 0 && holes["timeTo90PercentS"].doubleValue == 0.06
          && holes["finalValue"].doubleValue == 3,
          "missing samples are skipped, not counted as zero")

    // 逐列统计
    let stats = AIRunStepMetrics.statistics(times: [0, 0.1, 0.2, 0.3], values: [1, 3, nil, 5])
    check(stats["count"].intValue == 3 && stats["missing"].intValue == 1 && stats["min"].doubleValue == 1
          && stats["max"].doubleValue == 5 && stats["mean"].doubleValue == 3, "count, missing, min, max and mean")
    check(stats["std"].doubleValue.map { aiP2Near($0, (8.0 / 3.0).squareRoot(), 1e-6) } == true
          && stats["delta"].doubleValue == 4 && stats["rate"].doubleValue.map { aiP2Near($0, 4.0 / 0.3, 1e-6) } == true,
          "standard deviation, delta and rate")
    let none = AIRunStepMetrics.statistics(times: [0], values: [nil])
    check(none["available"].boolValue == false && none["missing"].intValue == 1, "an all-missing column is unavailable")

    // 序列：按列存，缺的给 null
    var series = AISampleSeries(topics: ["/A", "/B"], sampleIntervalTicks: 2)
    series.append(time: 0, values: [.double(1)], batteryVolts: 12.4, robotEnabled: true, axis0: 0.5)
    series.append(time: 0.04, values: [.double(2), .null], batteryVolts: nil, robotEnabled: false, axis0: nil)
    check(series.columnNames == ["t", "/A", "/B", "batteryVolts", "robotEnabled", "axis0"], "columns are t, topics, telemetry")
    check(series.numbers(column: "/A") == [1, 2] && series.numbers(column: "/B") == [nil, nil]
          && series.numbers(column: "batteryVolts") == [12.4, nil] && series.numbers(column: "/A/x") == [],
          "a column reads back as numbers with holes")
    check(series.values(column: "robotEnabled") == [.bool(true), .bool(false)] && series.values(column: "axis0")[1] == .null,
          "boolean telemetry stays boolean")
    let json = series.json()
    check(json["samples"].intValue == 2 && json["sampleIntervalTicks"].intValue == 2 && json["t"].arrayValue?.count == 2
          && json["/B"].arrayValue?.count == 2 && json["/B"].arrayValue?[1] == .null, "the JSON carries every column")
    check(series.valueCount == 10 && series.columnCount == 5, "the value budget counts sample × column")

    // 指标摘要：最小电压、使能样本数、视觉几项
    var vision = AISampleSeries(topics: [AISimTopics.latencyMs, AISimTopics.droppedFrames, AISimTopics.estimateError,
                                         AISimTopics.trackingError], sampleIntervalTicks: 1)
    for index in 0..<4 {
        vision.append(time: Double(index) * tick,
                      values: [.double(20), .int(Int64(index)), .double(0.1), .double(0.4)],
                      batteryVolts: index == 2 ? 11.2 : 12.0, robotEnabled: index != 0, axis0: nil)
    }
    let metrics = AIRunStepReport.metrics(for: vision, response: nil, setpoint: nil)
    let summary = metrics["summary"]
    check(summary["minimumBatteryVolts"].doubleValue == 11.2 && summary["enabledSamples"].intValue == 3, "voltage and enable counts")
    check(summary["vision"]["latencyMsMean"].doubleValue == 20 && summary["vision"]["latencyMsMax"].doubleValue == 20
          && summary["vision"]["droppedFramesDelta"].doubleValue == 3, "latency and dropped frames")
    check(summary["vision"]["estimateErrorMean"].doubleValue == 0.1 && summary["vision"]["trackingErrorMean"].doubleValue == 0.4,
          "the two pose errors are reported separately")
    check(metrics["stepResponse"] == .null && metrics["columns"]["batteryVolts"]["min"].doubleValue == 11.2,
          "no step response without a setpoint; telemetry columns get statistics")
    let plain = AIRunStepReport.metrics(for: series, response: nil, setpoint: nil)
    check(plain["summary"]["vision"] == .null, "no vision columns, no vision summary")

    // 最后一帧的预算
    check(AIRunStep.seriesValueCount(duration: 1, sampleIntervalTicks: 1, topicCount: 1) == 208,
          "one second at every tick with one topic is 52 samples × 4 columns")
    check(AIRunStep.seriesValueCount(duration: 1, sampleIntervalTicks: 50, topicCount: 1) == 12, "sampling every second")
    check(AIRunStep.seriesValueCount(duration: 300, sampleIntervalTicks: 1, topicCount: 32) > AIRunStep.maximumSeriesValues,
          "the longest run with the most topics does not fit in one line")
    check(AIRunStep.maximumSeriesValues == 30_000 && AIRunStep.maximumTopics == 32 && AIRunStep.maximumPresetWrites == 32,
          "the limits are the ones schema documents")
    check(AIRunStep.rounded(0.123456789) == 0.123457 && AIRunStep.rounded(Double.nan) == 0 && AIRunStep.rounded(-0.0) == 0,
          "series numbers are rounded to a millionth and never NaN")

    // 到点要走的拍数（#287）：按时长向上取整到整拍，不受 0.3 / 0.02 这类除法的浮点毛刺影响
    let tickCounts: [(Double, Int)] = [
        (2.5, 125), (2, 100), (1, 50), (0.6, 30), (0.3, 15), (0.333, 17), (0.61, 31), (0.6199, 31),
        (0.04, 2), (0.02, 1), (0.019, 1), (0.001, 1), (300, 15_000),
    ]
    for (duration, wanted) in tickCounts {
        check(AIRunStep.nominalTicks(forDuration: duration) == wanted,
              "\(duration) s is \(wanted) ticks (got \(AIRunStep.nominalTicks(forDuration: duration)))")
    }
    // 预算按同一份拍数算：1 秒、每拍一采是 50 拍 + 使能那一拍，再加 1 的余量；一个主题加三列遥测
    check((AIRunStep.nominalTicks(forDuration: 1) + 2) * (1 + AIRunStep.telemetryColumns.count)
              == AIRunStep.seriesValueCount(duration: 1, sampleIntervalTicks: 1, topicCount: 1),
          "the series budget is built on the same tick count")
}

// MARK: run-step 的请求

func aiPhase2RunStepRequestTests() {
    func parse(_ json: AIJSON, maximum: Double = 300) -> Result<AIRunStepRequest, AIDenial> {
        do {
            return .success(try AIRunStepRequest.parse(json, maximumDuration: maximum))
        } catch let denial as AIDenial {
            return .failure(denial)
        } catch {
            return .failure(AIDenial(code: .internalError, reason: "internal_error"))
        }
    }
    func refusal(_ json: AIJSON, _ code: AIErrorCode, _ reason: String, _ label: String, maximum: Double = 300,
                 file: StaticString = #file, line: UInt = #line) {
        if case .failure(let denial) = parse(json, maximum: maximum) {
            check(denial.code == code && denial.reason == reason, "\(label) is \(code.rawValue) \(reason) (got \(denial))",
                  file: file, line: line)
        } else {
            check(false, "\(label) is refused", file: file, line: line)
        }
    }

    // 最小请求与默认值
    guard case .success(let minimal) = parse(["duration": .double(1), "topics": ["/A"]]) else {
        check(false, "a duration and one topic parse")
        return
    }
    check(minimal.mode == .teleop && minimal.sampleIntervalTicks == 1 && minimal.settleTicks == AIRunStep.defaultSettleTicks
          && AIRunStep.defaultSettleTicks == 50 && minimal.presets.isEmpty
          && minimal.step == nil && minimal.input == nil && minimal.response == nil && minimal.setpoint == nil,
          "defaults: teleop, every tick, a second to settle, nothing preset")
    let preset: AIJSON = ["topic": "/Tuning/kP", "type": "double", "value": .double(2)]
    let full: AIJSON = ["duration": .int(2), "mode": "autonomous", "params": .array([preset]),
                        "step": ["topic": "/Tuning/setpoint", "type": "double", "value": .int(1)], "settleTicks": .int(5),
                        "input": ["axes": [.double(0.3)], "buttons": .int(5), "povs": [.int(90)]],
                        "topics": .array([.string("/Tuning/measurement")]),
                        "sampleIntervalTicks": .int(2), "response": "/Tuning/measurement", "setpoint": .double(1)]
    guard case .success(let request) = parse(full) else {
        check(false, "a full request parses")
        return
    }
    check(request.mode == .autonomous && request.settleTicks == 5 && request.sampleIntervalTicks == 2
          && request.presets.count == 1 && request.presets[0].type == "double" && request.step?.topic == AISimTopics.setpoint
          && request.response == AISimTopics.measurement && request.setpoint == 1, "every field is read")
    check(request.input == AIControlInput(axes: [0.3], buttons: 5, povs: [90]), "the bounded input is read")
    check(request.json["presets"].arrayValue?.count == 1 && request.json["input"]["axes"].arrayValue?.count == 1, "the request describes itself")

    // PID 阶跃试验的常见样子：采了被控量又给了阶跃，指标对象与目标值不用另写
    let inferred = parse(["duration": .double(1), "topics": .array([.string(AISimTopics.measurement)]),
                          "step": ["topic": .string(AISimTopics.setpoint), "type": "double", "value": .double(1.5)]])
    if case .success(let common) = inferred {
        check(common.response == AISimTopics.measurement && common.setpoint == 1.5, "response and setpoint follow the step")
    } else {
        check(false, "a bare PID step request parses")
    }
    let elsewhere = parse(["duration": .double(1), "topics": ["/A"], "step": ["topic": "/B", "type": "double", "value": .double(1)]])
    if case .success(let silent) = elsewhere {
        check(silent.response == nil && silent.setpoint == 1, "no measurement sampled, no step response promised")
    } else {
        check(false, "a step without the measurement sampled parses")
    }

    // 每一种写错的参数都有自己的原因标识
    let step: AIJSON = ["topic": "/Tuning/setpoint", "type": "double", "value": .double(1)]
    refusal(["duration": .null, "topics": ["/A"]], .invalidArgument, "invalid_duration", "a missing duration")
    refusal(["duration": .double(0), "topics": ["/A"]], .invalidArgument, "invalid_duration", "a zero duration")
    refusal(["duration": .double(-1), "topics": ["/A"]], .invalidArgument, "invalid_duration", "a negative duration")
    refusal(["duration": "1", "topics": ["/A"]], .invalidArgument, "invalid_duration", "a duration written as text")
    refusal(["duration": .double(301), "topics": ["/A"]], .exceededLimit, "enable_duration_exceeds_limit", "a duration over the limit")
    refusal(["duration": .double(6), "topics": ["/A"]], .exceededLimit, "enable_duration_exceeds_limit", "a lowered enable limit",
            maximum: 5)
    check(parse(["duration": .double(300), "topics": ["/A"], "sampleIntervalTicks": .int(50)]).aiP2Value != nil,
          "exactly the enable limit is allowed")
    refusal(["duration": .double(1), "mode": "practice", "topics": ["/A"]], .invalidArgument, "invalid_mode", "practice as a mode")
    refusal(["duration": .double(1), "mode": "bogus", "topics": ["/A"]], .invalidArgument, "invalid_mode", "an unknown mode")
    refusal(["duration": .double(1), "params": "x", "topics": ["/A"]], .invalidArgument, "invalid_params", "presets that are not a list")
    refusal(["duration": .double(1), "params": [["topic": "relative", "type": "double", "value": .double(1)]], "topics": ["/A"]],
            .invalidArgument, "invalid_topic", "a preset with a malformed topic")
    refusal(["duration": .double(1), "params": [["topic": "/A", "type": "number", "value": .double(1)]], "topics": ["/A"]],
            .invalidArgument, "invalid_type", "a preset with an unknown type")
    refusal(["duration": .double(1), "params": [["topic": "/A", "type": "int", "value": .double(1.5)]], "topics": ["/A"]],
            .invalidArgument, "invalid_value", "a preset whose value does not match its type")
    check(parse(["duration": .double(1), "step": step, "topics": ["/A"]]).aiP2Value?.step?.topic == "/Tuning/setpoint",
          "a typed step is accepted")
    refusal(["duration": .double(1), "step": ["topic": "relative", "type": "double", "value": .double(1)], "topics": ["/A"]],
            .invalidArgument, "invalid_topic", "a step with a malformed topic")
    refusal(["duration": .double(1), "step": ["topic": "/A", "type": "double", "value": "x"], "topics": ["/A"]],
            .invalidArgument, "invalid_value", "a step whose value is text")
    refusal(["duration": .double(1), "settleTicks": .int(101), "topics": ["/A"]], .invalidArgument, "invalid_settle_ticks", "too long a settle")
    refusal(["duration": .double(1), "settleTicks": .int(-1), "topics": ["/A"]], .invalidArgument, "invalid_settle_ticks", "a negative settle")
    refusal(["duration": .double(1), "input": ["slot": .int(6)], "topics": ["/A"]], .invalidArgument, "invalid_slot", "an input slot past the end")
    refusal(["duration": .double(1), "input": ["axes": ["x"]], "topics": ["/A"]], .invalidArgument, "invalid_axes", "an axis written as text")
    refusal(["duration": .double(1), "topics": .null], .invalidArgument, "topics_required", "no topics")
    refusal(["duration": .double(1), "topics": "/A"], .invalidArgument, "invalid_topic", "topics that are not a list")
    refusal(["duration": .double(1), "topics": ["relative"]], .invalidArgument, "invalid_topic", "a malformed sample topic")
    refusal(["duration": .double(1), "topics": ["/A", "/A"]], .invalidArgument, "invalid_topic", "the same topic twice")
    refusal(["duration": .double(1), "sampleIntervalTicks": .int(0), "topics": ["/A"]],
            .invalidArgument, "invalid_sample_interval_ticks", "sampling at tick zero")
    refusal(["duration": .double(1), "sampleIntervalTicks": .int(51), "topics": ["/A"]],
            .invalidArgument, "invalid_sample_interval_ticks", "sampling slower than once a second")
    refusal(["duration": .double(1), "sampleIntervalTicks": "x", "topics": ["/A"]],
            .invalidArgument, "invalid_sample_interval_ticks", "an interval written as text")
    refusal(["duration": .double(1), "response": "relative", "topics": ["/A"]], .invalidArgument, "invalid_topic", "a malformed response topic")
    refusal(["duration": .double(1), "setpoint": "x", "topics": ["/A"]], .invalidArgument, "invalid_setpoint", "a setpoint written as text")

    // 名额：预置写入、主题、序列预算
    func presetWrite(_ index: Int) -> AIJSON { .object(["topic": .string("/Tuning/P\(index)"), "type": "double", "value": .double(1)]) }
    check(parse(["duration": .double(1), "params": .array((0..<32).map { presetWrite($0) }), "topics": ["/A"]]).aiP2Value != nil,
          "32 preset writes fit")
    refusal(["duration": .double(1), "params": .array((0..<33).map { presetWrite($0) }), "topics": ["/A"]], .exceededLimit, "too_many_writes",
            "33 preset writes")
    refusal(["duration": .double(1), "params": .array((0..<32).map { presetWrite($0) }), "step": step, "topics": ["/A"]], .exceededLimit,
            "too_many_writes", "the step counts against the same budget")
    let topics = (0..<33).map { "/Topic/\($0)" }
    refusal(["duration": .double(1), "topics": .array(topics.map(AIJSON.string))], .exceededLimit, "too_many_topics", "33 topics")
    let crowded = parse(["duration": .double(300), "topics": .array((0..<32).map { AIJSON.string("/Topic/\($0)") })])
    if case .failure(let denial) = crowded {
        check(denial.code == .exceededLimit && denial.reason == "series_budget_exceeded"
              && denial.data?["needed"].intValue == 525_070 && denial.data?["limit"].intValue == 30_000,
              "a series that cannot fit one line is refused up front (\(String(describing: denial.data)))")
    } else {
        check(false, "300 seconds of 32 topics at every tick is refused")
    }
    let fits = parse(["duration": .double(300), "topics": ["/A"], "sampleIntervalTicks": .int(50)])
    check(fits.aiP2Value != nil, "the same run fits when sampled once a second")
    if case .success(let spaced) = fits {
        check(AIRunStep.seriesValueCount(duration: spaced.duration, sampleIntervalTicks: spaced.sampleIntervalTicks,
                                         topicCount: spaced.topics.count) == 302 * 4, "the budget is samples × columns")
    }

    // 指标所需的取值：阶跃写的是整数也行
    let whole = parse(["duration": .double(1), "topics": ["/A"], "step": ["topic": "/B", "type": "int", "value": .int(2)]])
    check(whole.aiP2Value?.setpoint == 2, "an integer step gives an integer setpoint")
}

// MARK: 回环硬锁的判定

func aiPhase2LoopbackLockTests() {
    // 控制面只认字面量 127.0.0.1，端口要齐
    let good = AIControlEndpoint(host: "127.0.0.1", controlPort: 1110, ntPort: 5810)
    check(AIControlPlane.loopbackDefect(good) == nil, "127.0.0.1 with both ports is the one accepted target")
    check(AIControlPlane.loopbackHost == "127.0.0.1", "the control plane dials one literal address")
    let refused = ["localhost", "::1", "[::1]", "127.0.0.2", "127.0.0.1 ", "0.0.0.0", "10.0.0.5", "172.22.11.2", "192.168.1.5",
                   "roborio-254-frc.local", "localhost.evil.example", "", "127.0.0.1:1110", "[::ffff:127.0.0.1]"]
    for host in refused {
        let denial = AIControlPlane.loopbackDefect(AIControlEndpoint(host: host, controlPort: 1110, ntPort: 5810))
        check(denial?.code == .deniedByPolicy && denial?.reason == "non_loopback_target",
              "\(host) is DENIED_BY_POLICY non_loopback_target (\(String(describing: denial)))")
    }
    for endpoint in [AIControlEndpoint(host: "127.0.0.1", controlPort: 0, ntPort: 5810),
                     AIControlEndpoint(host: "127.0.0.1", controlPort: 1110, ntPort: 0)] {
        check(AIControlPlane.loopbackDefect(endpoint)?.reason == "non_loopback_target", "a zero port is not a target")
    }

    // sim.start 的请求：非回环先于其他一切被拒
    func request(_ json: AIJSON) -> Result<AISimulatorRequest, AIDenial> {
        do {
            return .success(try AISimulatorRequest.parse(json))
        } catch let denial as AIDenial {
            return .failure(denial)
        } catch {
            return .failure(AIDenial(code: .internalError, reason: "internal_error"))
        }
    }
    func denied(_ json: AIJSON, _ label: String, file: StaticString = #file, line: UInt = #line) {
        if case .failure(let denial) = request(json) {
            check(denial.code == .deniedByPolicy && denial.reason == "non_loopback_target",
                  "\(label) is DENIED_BY_POLICY non_loopback_target (got \(denial))", file: file, line: line)
        } else {
            check(false, "\(label) is refused", file: file, line: line)
        }
    }
    for host in refused where !["::1", "[::1]", "127.0.0.2", "127.0.0.1 ", "", "localhost"].contains(host) {
        denied(["host": .string(host), "controlPort": .int(0), "ntPort": .int(0)], "sim.start to \(host)")
    }
    denied(["host": "10.0.0.5"], "a non-loopback host with no ports at all")
    // 其余回环写法不悄悄换地址：明说不支持
    for host in ["::1", "[::1]", "127.0.0.2"] {
        if case .failure(let denial) = request(["host": .string(host), "controlPort": .int(1110), "ntPort": .int(5810)]) {
            check(denial.code == .invalidArgument && denial.reason == "unsupported_loopback_host",
                  "\(host) is refused as unsupported, not silently redirected (got \(denial))")
        } else {
            check(false, "\(host) is refused as unsupported")
        }
    }
    // localhost 是 127.0.0.1 的别名
    if case .success(let aliased) = request(["host": "LOCALHOST", "controlPort": .int(1110), "ntPort": .int(5810)]) {
        check(aliased.attach == AIControlEndpoint(host: "127.0.0.1", controlPort: 1110, ntPort: 5810),
              "localhost attaches to the literal address")
    } else {
        check(false, "localhost is accepted as an alias")
    }
    if case .success(let attached) = request(["host": "127.0.0.1", "controlPort": .int(1110), "ntPort": .int(5810), "tcpPort": .int(1740)]) {
        check(attached.attach?.tcpPort == 1740, "the TCP port is optional and read")
    } else {
        check(false, "a full attach request parses")
    }

    // 端口与参数的校验
    let base: AIJSON = ["host": "127.0.0.1"]
    func invalid(_ json: AIJSON, _ reason: String, _ label: String) {
        if case .failure(let denial) = request(json), denial.code == .invalidArgument {
            check(denial.reason == reason, "\(label) is INVALID_ARGUMENT \(reason) (got \(denial.reason))")
        } else {
            check(false, "\(label) is INVALID_ARGUMENT \(reason)")
        }
    }
    invalid(base, "invalid_port", "no control port")
    invalid(["host": "127.0.0.1", "controlPort": .int(0), "ntPort": .int(5810)], "invalid_port", "control port zero")
    invalid(["host": "127.0.0.1", "controlPort": .int(65_536), "ntPort": .int(5810)], "invalid_port", "control port out of range")
    invalid(["host": "127.0.0.1", "controlPort": .int(1110)], "invalid_nt_port", "no NetworkTables port")
    invalid(["host": "127.0.0.1", "controlPort": .int(1110), "ntPort": .int(65_536)], "invalid_nt_port", "NetworkTables port out of range")
    invalid(["host": "127.0.0.1", "controlPort": .int(1110), "ntPort": .int(5810), "tcpPort": .int(65_536)], "invalid_tcp_port",
            "TCP port out of range")
    invalid(["host": .string(""), "controlPort": .int(1110), "ntPort": .int(5810)], "invalid_host", "an empty host")
    invalid(["plant": "bogus"], "invalid_plant", "an unknown plant")
    invalid(["seed": .int(-1)], "invalid_seed", "a negative seed")
    invalid(["seed": "x"], "invalid_seed", "a seed written as text")
    invalid(["simulator": "cloud"], "invalid_simulator", "an unknown simulator kind")
    if case .success(let plain) = request([:]) {
        check(plain == AISimulatorRequest() && plain.attach == nil, "an empty request starts the embedded PID plant with seed 1")
    } else {
        check(false, "an empty sim.start parses")
    }
    if case .success(let chosen) = request(["plant": "vision", "seed": .int(9_007_199_254_740_991), "simulator": "external"]) {
        check(chosen.plant == .vision && chosen.seed == 9_007_199_254_740_991 && chosen.simulator == "external"
              && chosen.json["seed"].intValue == 9_007_199_254_740_991, "a request round-trips through its normal form")
    } else {
        check(false, "vision with the largest exact seed parses")
    }

    // 没挂目标时，任何控制请求都到不了任何套接字：统一报「目标没挂上」
    let authority = AIPolicyAuthority(policy: .preset(.simOnly))
    let plane = AIControlPlane(policy: authority, leaseGuard: AILeaseGuard(policy: .preset(.simOnly)), options: {
        var options = AIControlPlane.Options()
        options.startClock = false
        return options
    }())
    check(!plane.isAttached && plane.nt4Client == nil && plane.attachedEndpoint == nil, "a fresh control plane has no target")
    let hint = AIDenial(code: .notConnected, reason: "target_not_attached", data: ["hint": .string("run sim start first")])
    for (method, params) in [("enable", ["duration": .double(1)]), ("mode.set", ["mode": "teleop"]),
                             ("input.set", ["axes": [.double(1)]]), ("input.clear", [:]),
                             // 参数里夹带别的主机与端口没有用：这一层没有「连到哪里」可改
                             ("nt.set", ["topic": "/Tuning/kP", "type": "double", "value": .double(1),
                                         "host": "10.0.0.5", "port": .int(5810)]),
                             ("practice.start", [:])] as [(String, AIJSON)] {
        do {
            let result = try plane.handle(method, params: params, session: "s")
            check(false, "\(method) without a target is refused (got \(result))")
        } catch let denial as AIDenial {
            check(denial == hint, "\(method) without a target says target_not_attached (got \(denial))")
        } catch {
            check(false, "\(method) without a target refuses with a stable code")
        }
    }
    do {
        _ = try plane.handle("lease.renew", params: ["leaseId": .int(1)], session: "s")
        check(false, "renewing a lease that was never granted is refused")
    } catch let denial as AIDenial {
        check(denial.code == .invalidArgument && denial.reason == "unknown_lease",
              "a lease that was never granted renews as INVALID_ARGUMENT unknown_lease (got \(denial))")
    } catch {
        check(false, "renewing an unknown lease refuses with a stable code")
    }

    // 挂不上非回环目标：判定在排队之前，不留任何状态
    for host in ["10.0.0.5", "172.22.11.2", "localhost", "::1", "127.0.0.2"] {
        do {
            try plane.attach(to: AIControlEndpoint(host: host, controlPort: 1110, ntPort: 5810), simulator: nil, mode: "attached")
            check(false, "attach to \(host) is refused")
        } catch let denial as AIDenial {
            check(denial.code == .deniedByPolicy && denial.reason == "non_loopback_target", "attach to \(host) is \(denial)")
        } catch {
            check(false, "attach to \(host) refuses with a stable code")
        }
    }
    check(!plane.isAttached && plane.attachedEndpoint == nil && plane.nt4Client == nil && !plane.isRobotEnabled,
          "a refused attach leaves nothing behind")
    check(plane.statusJSON["simulator"] == .null && plane.statusJSON["control"]["enabled"].boolValue == false,
          "status says there is no simulator and nothing is enabled")
    check(AIControlPlane.stopIdentifier("stopped_by_signal") == "stopped_by_signal"
          && AIControlPlane.stopIdentifier("Has Space") == nil && AIControlPlane.stopIdentifier("") == nil
          && AIControlPlane.stopIdentifier("9leading") == nil
          && AIControlPlane.stopIdentifier(String(repeating: "a", count: 65)) == nil
          && AIControlPlane.stopIdentifier("semi;colon") == nil && AIControlPlane.stopIdentifier("stop\nnow") == nil,
          "a stop reason is a short lower-case identifier, nothing else")
    plane.detach()
    plane.halt(reason: "test_over")
}
