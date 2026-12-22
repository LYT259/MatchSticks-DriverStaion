import Foundation
import DSCore

// MARK: - AI 内核回归（ADR-0022）
//
// 策略 / 租约 / 输入仲裁 / 审计与不可信数据 / JSON。租约与仲裁全部用注入的时钟，不靠真实等待。

func runAllAICoreTests() {
    runTest("aiJSONCodec", aiJSONCodecTests)
    runTest("aiPolicyLevels", aiPolicyLevelTests)
    runTest("aiPolicyTargetsAndLimits", aiPolicyTargetTests)
    runTest("aiPolicyHumanUpdate", aiPolicyHumanUpdateTests)
    runTest("aiLeaseGuard", aiLeaseGuardTests)
    runTest("aiInputArbitrator", aiInputArbitratorTests)
    runTest("aiUntrustedData", aiUntrustedDataTests)
    runTest("aiAuditLog", aiAuditLogTests)
    runTest("aiAuditLogReopen", aiAuditLogReopenTests)
    // #368：序号在轮转与重开之间只增不减；桌面分页与一次性读回逐条一致。旧版本轮转后从 1 重编留下的重号也在分页里核对。
    runTest("aiAuditSequenceAcrossRotation", aiAuditSequenceAcrossRotationTests)
    runTest("aiAuditSequenceBoundaries", aiAuditSequenceBoundariesTests)
    runTest("aiAuditSequenceExhausted", aiAuditSequenceExhaustedTests)
    runTest("aiAuditDesktopPaging", aiAuditDesktopPagingTests)
    runAIAuditSequenceRecovery405Tests()
    runAIAuditOwnershipTests()
    runTest("aiSafePath", aiSafePathTests)
}

func aiTempDirectory(_ label: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-driver-staion-ai-\(label)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func aiLoopback(_ host: String = "127.0.0.1") -> AIPolicyTarget {
    AIPolicyTarget.verify(configuredHost: host, resolvedAddresses: [host == "localhost" ? "127.0.0.1" : host],
                          peerAddress: "127.0.0.1")
}

private func aiApplied(_ outcome: AIInputArbitrator.Outcome) -> Bool {
    if case .applied = outcome { return true }
    return false
}

private func aiCaseName(_ error: AIJSONDecodeError) -> String {
    switch error {
    case .empty: return "empty"
    case .invalidUTF8: return "invalidUTF8"
    case .unexpectedCharacter: return "unexpectedCharacter"
    case .controlCharacterInString: return "controlCharacterInString"
    case .invalidEscape: return "invalidEscape"
    case .invalidNumber: return "invalidNumber"
    case .numberOutOfRange: return "numberOutOfRange"
    case .duplicateKey: return "duplicateKey"
    case .nestingTooDeep: return "nestingTooDeep"
    case .trailingData: return "trailingData"
    }
}

// MARK: JSON

func aiJSONCodecTests() {
    let value: AIJSON = ["b": true, "i": -5, "d": 1.5, "s": "中文\"\\\n\t", "n": .null,
                         "a": [1, "x", .bool(false), ["k": 2]]]
    let text = AIJSON.encodeToString(value)
    check(text.hasPrefix("{\"a\":[1,\"x\",false,{\"k\":2}],\"b\":true"),
          "object keys are sorted and output is compact (\(text.prefix(40)))")
    check((try? AIJSON.decode(text)) == value, "round-trips nested values")
    check(AIJSON.encodeLine(["a": 1]).last == 0x0A, "encodeLine ends with exactly one newline")
    check(AIJSON.encodeToString(["x": .double(Double.nan), "y": .double(.infinity)]) == "{\"x\":null,\"y\":null}",
          "non-finite doubles encode as null")
    check(AIJSON.encodeToString(["s": "\u{1B}[31m"]) == "{\"s\":\"\\u001B[31m\"}", "control characters are escaped on output")

    // 取值
    check(value["a"][3]["k"].intValue == 2, "nested key access")
    check(AIJSON.string("x")["k"].isNull, "key access on a non-object gives null")
    check(AIJSON.array([1])[5].isNull, "out-of-range index gives null")
    check(AIJSON.int(3).doubleValue == 3 && AIJSON.double(1.5).intValue == nil, "numeric accessors")
    check(AIJSON.double(Double.nan).doubleValue == nil, "non-finite double reads back as nil")

    // 严格拒绝：每一类输入都必须报出对应的错误，不能猜
    func rejects(_ input: String, _ label: String, _ expected: String? = nil) {
        do {
            _ = try AIJSON.decode(input)
            check(false, "JSON rejects \(label)")
        } catch let error as AIJSONDecodeError {
            let name = aiCaseName(error)
            if let expected {
                check(name == expected, "JSON rejects \(label) as \(expected) (got \(error))")
            } else {
                check(true, "JSON rejects \(label) (\(name))")
            }
        } catch {
            check(false, "JSON rejects \(label) with AIJSONDecodeError")
        }
    }
    rejects("", "empty input", "empty")
    rejects("  \n", "whitespace-only input", "empty")
    rejects("{\"a\":1,\"a\":2}", "duplicate keys", "duplicateKey")
    rejects("{\"a\":1} {\"b\":2}", "trailing data", "trailingData")
    rejects("{\"a\":\"\u{1B}[31m\"}", "a bare control character inside a string", "controlCharacterInString")
    rejects("{\"a\":\"\n\"}", "a bare newline inside a string", "controlCharacterInString")
    rejects("{\"a\":\"\\x41\"}", "an unknown escape", "invalidEscape")
    rejects("{\"a\":01}", "a number with a leading zero")
    rejects("{\"a\":1.}", "a number without digits after the point")
    rejects("{\"a\":+1}", "a leading plus sign")
    rejects("{\"a\":1e999}", "a number beyond double range")
    check((try? AIJSON.decode("{\"a\":99999999999999999999}"))?["a"].doubleValue == 1e20
          && (try? AIJSON.decode("{\"a\":99999999999999999999}"))?["a"].intValue == nil,
          "an integer literal beyond 64 bits reads back as a double, never as an int")
    rejects("{\"a\":1e999}", "infinity")
    rejects("{\"a\":-1e999}", "-infinity")
    rejects("[1,]", "a trailing comma")
    rejects("{\"a\":tru}", "a truncated literal")
    rejects("{'a':1}", "single quotes")
    rejects("{\"a\":\"\\uD800\"}", "a lone surrogate")
    rejects("nan", "a bare NaN")
    do {
        _ = try AIJSON.decode(Data([0xFF, 0xFE, 0x7B]))
        check(false, "JSON rejects invalid UTF-8")
    } catch let error as AIJSONDecodeError {
        check(aiCaseName(error) == "invalidUTF8", "JSON rejects invalid UTF-8 as invalidUTF8 (got \(error))")
    } catch {
        check(false, "JSON rejects invalid UTF-8 with AIJSONDecodeError")
    }

    // 指数标记大小写等价（#161）：大写 E 曾被写成 'n' 的字节，合法的数字因此报 trailing data
    check((try? AIJSON.decode("1E5"))?.doubleValue == 100_000, "1E5 parses")
    check((try? AIJSON.decode("1.5E-3"))?.doubleValue == 0.0015, "1.5E-3 parses")
    check((try? AIJSON.decode("-2E+4"))?.doubleValue == -20_000, "-2E+4 parses")
    check((try? AIJSON.decode("[1e5,1E5,1E+2,2.5E2]"))?.arrayValue?.compactMap { $0.doubleValue }
          == [100_000, 100_000, 100, 250], "e and E mean the same thing")
    check((try? AIJSON.decode("{\"v\":6.02E23}"))?["v"].doubleValue == 6.02e23, "an uppercase E inside an object")
    rejects("1n5", "'n' where an exponent marker belongs", "trailingData")
    rejects("{\"a\":1E}", "an uppercase exponent marker without digits", "invalidNumber")

    // UTF-8 按字节严格校验（#161）：非法序列会被换成 3 字节的 U+FFFD，长度不变的那一类以前漏过
    func rejectsBytes(_ bytes: [UInt8], _ label: String) {
        do {
            _ = try AIJSON.decode(Data(bytes))
            check(false, "JSON rejects \(label)")
        } catch let error as AIJSONDecodeError {
            check(aiCaseName(error) == "invalidUTF8", "JSON rejects \(label) as invalidUTF8 (got \(error))")
        } catch {
            check(false, "JSON rejects \(label) with AIJSONDecodeError")
        }
    }
    func quoted(_ bytes: [UInt8]) -> [UInt8] { [0x22] + bytes + [0x22] }
    rejectsBytes(quoted([0xF0, 0x90, 0x80]), "a 4-byte sequence cut to 3 bytes")
    rejectsBytes(quoted([0xE0, 0x80, 0x80]), "an overlong 3-byte encoding of NUL")
    rejectsBytes(quoted([0xE0, 0x9F, 0xBF]), "an overlong 3-byte encoding of U+07FF")
    rejectsBytes(quoted([0xED, 0xA0, 0x80]), "a UTF-8 encoded high surrogate")
    rejectsBytes(quoted([0xED, 0xBF, 0xBF]), "a UTF-8 encoded low surrogate")
    rejectsBytes([0x5B, 0x22, 0xEF, 0xBF, 0xBD, 0xF0, 0x90, 0x80, 0x22, 0x5D], "an invalid sequence after a real U+FFFD")
    rejectsBytes([0x5B, 0x22, 0xF0, 0x9F, 0x98, 0x80, 0x22, 0x2C, 0x22, 0xE0, 0x80, 0x80, 0x22, 0x5D],
                 "an invalid sequence after a valid 4-byte character")
    rejectsBytes(quoted([0xC0, 0xAF]), "an overlong 2-byte encoding")
    rejectsBytes(quoted([0xF0, 0x8F, 0xBF, 0xBF]), "an overlong 4-byte encoding")
    rejectsBytes(quoted([0xF4, 0x90, 0x80, 0x80]), "a code point above U+10FFFF")
    rejectsBytes(quoted([0xF8, 0x88, 0x80, 0x80, 0x80]), "a 5-byte sequence")
    rejectsBytes(quoted([0xFF]), "0xFF")
    rejectsBytes(quoted([0x80]), "a stray continuation byte")
    rejectsBytes(quoted([0xBF, 0x41]), "a continuation byte followed by ASCII")
    rejectsBytes(quoted([0xC2]), "a 2-byte lead at the end of input")
    rejectsBytes(quoted([0xE4, 0xB8]), "a 3-byte sequence cut to 2 bytes")
    rejectsBytes(quoted([0xF0, 0x9F, 0x98]), "a 4-byte sequence cut to 3 bytes before the closing quote")
    rejectsBytes(quoted([0xF0, 0x9F, 0x98, 0x80, 0xC2]), "a lead byte at the end after a valid character")
    rejectsBytes(quoted([0xC2, 0x41]), "a lead byte followed by ASCII")
    rejectsBytes(quoted([0xE4, 0xB8, 0x41]), "a 3-byte lead followed by ASCII")
    rejectsBytes(quoted([0xF0, 0x90, 0x41, 0x80]), "a 4-byte sequence with ASCII in the middle")
    rejectsBytes(Data("[]".utf8) + [0xC2], "an invalid sequence after valid JSON")
    check((try? AIJSON.decode(Data(quoted([0xE4, 0xB8, 0xAD, 0xF0, 0x9F, 0x98, 0x80, 0xEF, 0xBF, 0xBD]))))?.stringValue
          == "中😀\u{FFFD}", "valid UTF-8 of every length passes unchanged, including a real U+FFFD")
    check((try? AIJSON.decode(Data(quoted([0xEF, 0xBF, 0xBD]))))?.stringValue == "\u{FFFD}", "U+FFFD written by a client is kept as data")
    // 与标准库的修复式解码器逐项对照：解码再编回 UTF-8，当且仅当输入合法时与原字节逐一相同
    // （任何坏序列都会被换成 U+FFFD 而改变字节）。覆盖每一类首字节，配上全部第二字节和边界附近的后续字节。
    var compared = 0
    var mismatches = 0
    func compareWithStandardLibrary(_ bytes: [UInt8]) {
        compared += 1
        let roundTrips = Array(String(decoding: bytes, as: UTF8.self).utf8) == bytes
        if AIJSON.isValidUTF8(bytes) != roundTrips { mismatches += 1 }
    }
    for lead in [0x00, 0x7F, 0x80, 0xBF, 0xC0, 0xC1, 0xC2, 0xDF, 0xE0, 0xE1, 0xEC, 0xED, 0xEE, 0xEF, 0xF0, 0xF4, 0xF5, 0xFF] {
        compareWithStandardLibrary([UInt8(lead)])
        for second in 0...255 {
            compareWithStandardLibrary([UInt8(lead), UInt8(second)])
            for third in [0x00, 0x7F, 0x80, 0x9F, 0xA0, 0xBF, 0xC0, 0xFF] {
                compareWithStandardLibrary([UInt8(lead), UInt8(second), UInt8(third)])
                for fourth in [0x7F, 0x80, 0xBF, 0xC0] {
                    compareWithStandardLibrary([UInt8(lead), UInt8(second), UInt8(third), UInt8(fourth)])
                }
            }
        }
    }
    check(compared > 100_000 && mismatches == 0,
          "byte-level UTF-8 validation agrees with the standard library's strict decoder on \(compared) sequences (\(mismatches) mismatches)")

    // 嵌套深度有上限：默认 64 层，超了报错而不是栈溢出
    let deep = String(repeating: "[", count: 70) + String(repeating: "]", count: 70)
    rejects(deep, "nesting beyond the default depth", "nestingTooDeep")
    let wide = String(repeating: "[", count: 90) + String(repeating: "]", count: 90)
    check((try? AIJSON.decode(wide, maxDepth: 100)) != nil, "a higher depth limit is honoured")
    let wideEnough = String(repeating: "[", count: 60) + String(repeating: "]", count: 60)
    check((try? AIJSON.decode(wideEnough)) != nil, "nesting within the default depth is accepted")

    // 乱码喂进去不崩：固定种子的伪随机串
    var state: UInt64 = 0x9E3779B97F4A7C15
    var accepted = 0
    for _ in 0..<3000 {
        var bytes: [UInt8] = []
        let length = Int(state % 24)
        for _ in 0..<length {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            bytes.append(UInt8(truncatingIfNeeded: state >> 33))
        }
        if (try? AIJSON.decode(Data(bytes))) != nil { accepted += 1 }
    }
    check(true, "3000 random byte strings decoded without a crash (\(accepted) happened to be valid JSON)")

    // 数字字面量与取值
    let numbers: AIJSON = ["a": 1, "b": -2, "c": 1.25, "d": .int(Int64.max)]
    check(numbers["a"].intValue == 1 && numbers["b"].intValue == -2 && numbers["c"].doubleValue == 1.25, "integer literals")
    check(numbers["d"].intValue == Int64.max, "Int64.max survives the round trip")
    check((try? AIJSON.decode("{\"a\":1.0}"))?["a"].intValue == nil, "1.0 is not an integer")
}

// MARK: 策略

func aiPolicyLevelTests() {
    let loop = aiLoopback()
    check(loop.verifiedLoopback, "127.0.0.1 with a loopback peer verifies as loopback")
    let off = AIPolicy.default
    check(off.level == .off, "the default policy is Off")

    // Off：什么都做不了，连连接都不行
    let everything: [AIAction] = [
        .attach, .read(.status), .read(.console), .read(.logs), .nt4Read(target: loop),
        .enable(mode: .teleop, target: loop, duration: 1), .setMode(mode: .teleop, target: loop),
        .virtualInput(target: loop), .nt4Write(topic: "/X", target: loop),
        .restartRobotCode(target: loop), .rebootRoboRIO(target: loop), .practice(target: loop),
    ]
    for action in everything {
        guard case .denied(let denial) = off.evaluate(action) else {
            check(false, "Off denies \(action.name)")
            continue
        }
        check(denial.code == .deniedByPolicy && denial.reason == "ai_interface_off", "Off denies \(action.name) with DENIED_BY_POLICY")
    }
    check(off.evaluate(.attach).isAllowed == false, "Off denies attach")

    // Read-Only：能连能读，碰不到任何控制
    let readOnly = AIPolicy.headlessReadOnly
    check(readOnly.level == .readOnly, "the headless policy is Read-Only")
    check(readOnly.evaluate(.attach).isAllowed, "Read-Only allows attach")
    for kind in AIReadKind.allCases {
        check(readOnly.evaluate(.read(kind)).isAllowed, "Read-Only allows reading \(kind.rawValue)")
    }
    check(readOnly.evaluate(.nt4Read(target: loop)).isAllowed, "Read-Only allows reading NetworkTables on loopback")
    for action in everything.dropFirst(5) {
        guard case .denied(let denial) = readOnly.evaluate(action) else {
            check(false, "Read-Only denies \(action.name)")
            continue
        }
        check(denial.code == .deniedByPolicy && denial.reason == "level_is_read_only", "Read-Only denies \(action.name)")
    }
    check(readOnly.guardrails.maxStickMagnitude == 0 && !readOnly.guardrails.allowRealRobot, "the headless policy has no control guardrails")
    check(AIPolicy.permanentlyAbsentMethods.count >= 12, "the permanently absent method list is populated")

    // 各档位：档位越高能力越多；没有哪一档默认允许控制真机或重启代码
    var previous: AIPermissionLevel?
    for level in AIPermissionLevel.allCases {
        let policy = AIPolicy.preset(level)
        check(policy.level == level, "preset(\(level.rawValue)) keeps its level")
        check(!policy.guardrails.allowRealRobot, "\(level.rawValue) does not allow a real robot by default")
        check(!policy.guardrails.allowRestartRobotCode && !policy.guardrails.allowRebootRoboRIO,
              "\(level.rawValue) does not allow restart or reboot by default")
        if let previous {
            check(previous < level, "levels are ordered (\(previous.rawValue) < \(level.rawValue))")
        }
        previous = level
    }
    check(AIPermissionLevel.off.idleFallback == .off && AIPermissionLevel.fullAccess.idleFallback == .readOnly,
          "idle fallback is Off for Off and Read-Only for everything else")

    // Sim-Only：回环上可以控制，真机一律不行
    let sim = AIPolicy.preset(.simOnly)
    check(sim.evaluate(.enable(mode: .teleop, target: loop, duration: 10)).isAllowed, "Sim-Only allows a 10 s teleop lease on loopback")
    check(sim.evaluate(.virtualInput(target: loop)).isAllowed, "Sim-Only allows virtual input on loopback")
    check(sim.evaluate(.nt4Write(topic: "/Anything/X", target: loop)).isAllowed, "Sim-Only allows NetworkTables writes on loopback")
    let real = AIPolicyTarget(host: "10.0.0.2")
    check(!real.verifiedLoopback, "an unverified target is treated as a real robot")
    guard case .denied(let simReal) = sim.evaluate(.enable(mode: .teleop, target: real, duration: 1)) else {
        check(false, "Sim-Only denies enabling a real robot")
        return
    }
    check(simReal.reason == "sim_only_forces_loopback" && simReal.missing == "simOnly", "Sim-Only forces loopback")

    // Ask-Before-Act：5 秒上限、只许 Teleop、真机要先审批
    let ask = AIPolicy.preset(.askBeforeAct)
    guard case .denied(let tooLong) = ask.evaluate(.enable(mode: .teleop, target: loop, duration: 10)) else {
        check(false, "Ask-Before-Act rejects a 10 s enable")
        return
    }
    check(tooLong.code == .exceededLimit && tooLong.missing == "maxEnableDurationSeconds", "enable duration is capped")
    guard case .denied(let mode) = ask.evaluate(.enable(mode: .autonomous, target: loop, duration: 1)) else {
        check(false, "Ask-Before-Act rejects autonomous")
        return
    }
    check(mode.reason == "mode_not_allowed" && mode.missing == "allowedModes.autonomous", "mode allowlist is enforced")
    guard case .denied(let badDuration) = ask.evaluate(.enable(mode: .teleop, target: loop, duration: .nan)) else {
        check(false, "a NaN duration is rejected")
        return
    }
    check(badDuration.code == .invalidArgument, "a NaN duration is INVALID_ARGUMENT")

    var realAllowed = AIPolicy.preset(.askBeforeAct)
    realAllowed.guardrails.allowRealRobot = true
    let verifiedReal = AIPolicyTarget.verify(configuredHost: "10.0.0.2", resolvedAddresses: ["10.0.0.2"], peerAddress: "10.0.0.2")
    check(!verifiedReal.verifiedLoopback && verifiedReal.rejection == nil, "a consistent real target is allowed but not loopback")
    guard case .requiresApproval(let request) = realAllowed.evaluate(.enable(mode: .teleop, target: verifiedReal, duration: 1)) else {
        check(false, "Ask-Before-Act asks before enabling a real robot")
        return
    }
    check(request.reason == "per_enable_approval" && request.target == "10.0.0.2" && request.action == "enable",
          "the enable approval request names the action and target")
    guard case .requiresApproval(let modeRequest) = realAllowed.evaluate(.setMode(mode: .teleop, target: verifiedReal)) else {
        check(false, "Ask-Before-Act asks before a mode change on a real robot")
        return
    }
    check(modeRequest.reason == "ask_before_act" && modeRequest.action == "mode.set", "other real-robot actions ask with ask_before_act")
    realAllowed.guardrails.requirePerEnableApproval = false
    if case .requiresApproval(let plain) = realAllowed.evaluate(.enable(mode: .teleop, target: verifiedReal, duration: 1)) {
        check(plain.reason == "ask_before_act", "without per-enable approval the level still asks")
    } else {
        check(false, "Ask-Before-Act still asks for a real enable without per-enable approval")
    }
    guard case .denied(let noReal) = AIPolicy.preset(.askBeforeAct).evaluate(.enable(mode: .teleop, target: verifiedReal, duration: 1)) else {
        check(false, "a real robot is denied while allowRealRobot is off")
        return
    }
    check(noReal.reason == "real_robot_not_allowed" && noReal.missing == "allowRealRobot", "real robots need allowRealRobot")

    // Full-Access：档位本身不放行真机；人勾了「允许真机」之后，真机使能默认仍逐次审批
    var full = AIPolicy.preset(.fullAccess)
    check(full.evaluate(.practice(target: loop)).isAllowed, "Full-Access allows practice on loopback")
    guard case .denied(let stillReal) = full.evaluate(.enable(mode: .teleop, target: verifiedReal, duration: 5)) else {
        check(false, "Full-Access still denies a real robot until a human allows it")
        return
    }
    check(stillReal.reason == "real_robot_not_allowed", "the level alone never allows a real robot")
    full.guardrails.allowRealRobot = true
    if case .requiresApproval(let perEnable) = full.evaluate(.enable(mode: .teleop, target: verifiedReal, duration: 5)) {
        check(perEnable.reason == "per_enable_approval", "real enables need per-enable approval by default")
    } else {
        check(false, "Full-Access asks before each real enable by default")
    }
    full.guardrails.requirePerEnableApproval = false
    check(full.evaluate(.enable(mode: .teleop, target: verifiedReal, duration: 5)).isAllowed,
          "per-enable approval can be turned off by a human for a real target")
    guard case .denied(let restart) = full.evaluate(.restartRobotCode(target: loop)) else {
        check(false, "restarting robot code stays denied unless a human allows it")
        return
    }
    check(restart.reason == "restart_robot_code_not_allowed", "restart is a separate, off-by-default guardrail")
    guard case .denied(let reboot) = full.evaluate(.rebootRoboRIO(target: loop)) else {
        check(false, "rebooting the roboRIO stays denied unless a human allows it")
        return
    }
    check(reboot.reason == "reboot_roborio_not_allowed", "reboot is a separate, off-by-default guardrail")

    // Bench-Tuning：只能写白名单前缀
    let bench = AIPolicy.preset(.benchTuning)
    check(bench.evaluate(.nt4Write(topic: "/SmartDashboard/kP", target: loop)).isAllowed, "Bench-Tuning allows /SmartDashboard/")
    check(bench.evaluate(.nt4Write(topic: "/Tuning/x", target: loop)).isAllowed, "Bench-Tuning allows /Tuning/")
    guard case .denied(let prefix) = bench.evaluate(.nt4Write(topic: "/LiveWindow/Swerve/x", target: loop)) else {
        check(false, "Bench-Tuning denies a topic outside the prefix allowlist")
        return
    }
    check(prefix.reason == "nt4_topic_prefix_not_allowed", "prefix allowlist is enforced")
    guard case .denied(let invalidTopic) = bench.evaluate(.nt4Write(topic: "no-leading-slash", target: loop)) else {
        check(false, "an invalid topic name is rejected")
        return
    }
    check(invalidTopic.code == .invalidArgument, "an invalid topic name is INVALID_ARGUMENT")

    // 错误码：互不相同的退出码，避开 shell 另有含义的 1 与 126–165
    let codes = Set(AIErrorCode.allCases.map { $0.exitCode })
    var distinct = Set<Int32>()
    for code in AIErrorCode.allCases where code != .methodNotFound { distinct.insert(code.exitCode) }
    check(distinct.count == AIErrorCode.allCases.count - 1, "error codes map to distinct exit codes (methodNotFound shares 2 with invalidArgument)")
    check(codes.allSatisfy { $0 != 0 && $0 != 1 && !(126...165).contains($0) }, "exit codes avoid 0, 1 and 126-165")
    check(AIErrorCode.methodNotFound.exitCode == AIErrorCode.invalidArgument.exitCode, "METHOD_NOT_FOUND is an argument error")
    check(AIErrorCode(rawValue: "DENIED_BY_POLICY") == .deniedByPolicy, "error codes round-trip through their wire name")
    check((try? AIJSON.decode(AIJSON.encodeToString(.array(AIErrorCode.allCases.map { $0.json })))) != nil, "error code JSON is valid")

    // 动作名与策略快照
    check(AIAction.nt4Write(topic: "/X", target: loop).name == "nt4.write" && AIAction.read(.console).name == "read.console",
          "actions have stable names for the audit log")
    let snapshot = readOnly.json
    check(snapshot["level"].stringValue == "readOnly" && snapshot["allows"]["attach"].boolValue == true
          && snapshot["allows"]["control"].boolValue == false && snapshot["allows"]["realRobot"].boolValue == false,
          "the policy snapshot reports level and capabilities")
}

func aiPolicyTargetTests() {
    // 回环的判定
    for host in ["127.0.0.1", "127.5.6.7", "localhost", "LOCALHOST", "::1"] {
        check(AIPolicy.isLoopbackHost(host), "\(host) is loopback")
    }
    for host in ["10.0.0.2", "192.168.1.2", "0.0.0.0", "localhost.evil.example", "127.0.0.1.evil.example", "", "172.17.0.1"] {
        check(!AIPolicy.isLoopbackHost(host), "\(host) is not loopback")
    }
    check(AIPolicy.isLoopbackAddress("127.0.0.1") && !AIPolicy.isLoopbackAddress("128.0.0.1"), "loopback is 127.0.0.0/8")

    // IPv6 回环（#160）：策略层认 ::1，方括号写法是同一个地址；拨号层另有自己的限制（ipv6_not_supported）
    check(AIPolicy.isLoopbackAddress("::1") && AIPolicy.isLoopbackAddress("[::1]"),
          "::1 is a loopback address, bracketed or not")
    let ipv6 = AIPolicyTarget.verify(configuredHost: "::1", resolvedAddresses: ["::1"], peerAddress: "::1")
    check(ipv6.verifiedLoopback && ipv6.rejection == nil, "an all-::1 target is a verified loopback target")
    let dualStack = AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["::1", "127.0.0.1"],
                                          peerAddress: "127.0.0.1")
    check(dualStack.verifiedLoopback && dualStack.rejection == nil,
          "a dual-stack localhost answer connected over IPv4 is a verified loopback target")
    let overV6 = AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["::1", "127.0.0.1"], peerAddress: "::1")
    check(overV6.verifiedLoopback && overV6.rejection == nil,
          "a dual-stack localhost answer connected over ::1 is a verified loopback target")

    // 只认规范写法：展开的 IPv6、前导零、IPv4 映射地址都不当回环
    for text in ["0:0:0:0:0:0:0:1", "0000:0000:0000:0000:0000:0000:0000:0001", "0::1", "::01", "::0", "::", "::2",
                 "0:0:0:0:0:0:0:0", "::ffff:127.0.0.1", "::ffff:7f00:1", "0:0:0:0:0:ffff:7f00:1",
                 "127.0.0.01", "0127.0.0.1", "127.000.000.001", "127.0.0.0.1", "127.0.0.1 ", "[::1].evil.example",
                 "[::1]:9000"] {
        check(!AIPolicy.isLoopbackAddress(text) && !AIPolicy.isLoopbackHost(text),
              "\(text.debugDescription) is not accepted as loopback")
    }
    check(AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["::ffff:127.0.0.1"], peerAddress: nil)
            .rejection?.reason == "resolved_target_not_loopback",
          "an IPv4-mapped loopback address in the answer is rejected")
    check(AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["::1", "::ffff:127.0.0.1"], peerAddress: nil)
            .rejection?.reason == "resolved_target_not_loopback",
          "one IPv4-mapped address next to ::1 is still a rejection")
    check(AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["::1", "127.0.0.1"], peerAddress: "::ffff:127.0.0.1")
            .rejection?.reason == "peer_not_loopback",
          "an IPv4-mapped peer is not a loopback peer")
    let mapped = AIPolicyTarget.verify(configuredHost: "::ffff:127.0.0.1", resolvedAddresses: ["::ffff:127.0.0.1"],
                                       peerAddress: "::ffff:127.0.0.1")
    check(!mapped.verifiedLoopback && mapped.rejection == nil, "an IPv4-mapped target is treated as a real target, not as loopback")
    let padded = AIPolicyTarget.verify(configuredHost: "127.0.0.01", resolvedAddresses: ["127.0.0.1"], peerAddress: "127.0.0.1")
    check(!padded.verifiedLoopback && padded.rejection == nil, "a zero-padded IPv4 literal is treated as a real target, not as loopback")
    check(AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["127.0.0.01"], peerAddress: nil)
            .rejection?.reason == "resolved_target_not_loopback",
          "a zero-padded address in the answer is rejected")

    // 三重核验：配置目标、解析结果、已连接对端
    func rejection(_ host: String, _ resolved: [String]?, _ peer: String?) -> AIDenial? {
        AIPolicyTarget.verify(configuredHost: host, resolvedAddresses: resolved, peerAddress: peer).rejection
    }
    check(rejection("localhost", ["127.0.0.1"], "127.0.0.1") == nil, "a consistent loopback target passes")
    check(rejection("localhost", ["10.0.0.5"], nil)?.reason == "resolved_target_not_loopback",
          "a loopback name resolving elsewhere is rejected")
    check(rejection("localhost", ["127.0.0.1", "10.0.0.5"], nil)?.reason == "resolved_target_not_loopback",
          "one non-loopback address in the answer is enough to reject")
    check(rejection("localhost", ["127.0.0.1"], "10.0.0.9")?.reason == "peer_not_loopback",
          "connecting to a non-loopback peer is rejected")
    check(rejection("localhost", [], nil)?.reason == "target_unresolvable", "an empty answer is rejected")
    check(rejection("", nil, nil)?.code == .invalidArgument, "an empty host is invalid")
    check(rejection("local host", nil, nil)?.code == .invalidArgument, "whitespace in a host is invalid")
    check(rejection("localhost", nil, nil) == nil, "a loopback name before resolution is not a defect")
    check(rejection("10.0.0.2", ["10.0.0.2"], "10.0.0.2") == nil, "a consistent real target has no defect, it just is not loopback")
    check(AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["127.0.0.1"], peerAddress: "127.0.0.1").verifiedLoopback,
          "all three loopback make a verified loopback target")
    check(!AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: nil, peerAddress: nil).verifiedLoopback,
          "an unresolved loopback name is not yet verified")
    check(!AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["127.0.0.1"], peerAddress: nil).verifiedLoopback,
          "a loopback target stays unverified until the peer is known")
    check(!AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: nil, peerAddress: "127.0.0.1").verifiedLoopback,
          "a loopback target stays unverified until the name is resolved")

    // 目标带拒绝时，动作直接被拒，原样带回原因
    let tampered = AIPolicyTarget.verify(configuredHost: "localhost", resolvedAddresses: ["127.0.0.1"], peerAddress: "10.0.0.9")
    guard case .denied(let denial) = AIPolicy.headlessReadOnly.evaluate(.nt4Read(target: tampered)) else {
        check(false, "a tampered target is denied")
        return
    }
    check(denial.reason == "peer_not_loopback" && denial.code == .deniedByPolicy, "the target's rejection is returned as is")

    // 护栏就地合法化：写进去的值不可能越界
    var guardrails = AIGuardrails()
    guardrails.maxStickMagnitude = 7
    check(guardrails.maxStickMagnitude == 1, "stick magnitude is capped at 1")
    guardrails.maxStickMagnitude = -0.5
    check(guardrails.maxStickMagnitude == 0, "a negative stick magnitude becomes 0")
    guardrails.maxStickMagnitude = .nan
    check(guardrails.maxStickMagnitude == 0, "a NaN stick magnitude becomes 0")
    guardrails.maxStickMagnitude = .infinity
    check(guardrails.maxStickMagnitude == 0, "an infinite stick magnitude becomes 0")
    guardrails.maxEnableDurationSeconds = 99_999
    check(guardrails.maxEnableDurationSeconds == AIGuardrails.maximumEnableDurationSeconds, "enable duration has a ceiling")
    guardrails.maxEnableDurationSeconds = -3
    check(guardrails.maxEnableDurationSeconds == 0, "a negative enable duration becomes 0")
    guardrails.leaseIntervalSeconds = 0
    check(guardrails.leaseIntervalSeconds == AIGuardrails.minimumLeaseIntervalSeconds, "the lease interval has a floor")
    guardrails.leaseIntervalSeconds = 999
    check(guardrails.leaseIntervalSeconds == AIGuardrails.maximumLeaseIntervalSeconds, "the lease interval has a ceiling")
    guardrails.idleRevokeSeconds = 0.001
    check(guardrails.idleRevokeSeconds == AIGuardrails.minimumIdleRevokeSeconds, "idle revoke has a floor")
    guardrails.nt4WritePrefixAllowlist = [" /B/", "/A/", "/A/", "", "  "]
    check(guardrails.nt4WritePrefixAllowlist == ["/A/", "/B/"], "prefix allowlist is trimmed, de-duplicated and sorted")

    // 轴值硬裁剪：NaN 与无穷大归零，-0 归成 0
    check(AIPolicy.clampAxis(.nan, magnitude: 1) == 0, "NaN axis becomes 0")
    check(AIPolicy.clampAxis(.infinity, magnitude: 1) == 0, "+inf axis becomes 0")
    check(AIPolicy.clampAxis(-.infinity, magnitude: 1) == 0, "-inf axis becomes 0")
    check(AIPolicy.clampAxis(-0.0, magnitude: 1) == 0, "-0 axis becomes 0")
    check(1 / AIPolicy.clampAxis(-0.0, magnitude: 1) > 0, "the zeroed axis is a positive zero")
    check(AIPolicy.clampAxis(1.5, magnitude: 1) == 1 && AIPolicy.clampAxis(-1.5, magnitude: 1) == -1, "axes are clipped to the magnitude")
    check(AIPolicy.clampAxis(0.9, magnitude: 0.25) == 0.25 && AIPolicy.clampAxis(0.1, magnitude: 0.25) == 0.1, "a smaller magnitude clips more")
    check(AIPolicy.clampAxis(0.9, magnitude: 0) == 0, "magnitude 0 zeroes every axis")
    check(AIPolicy.clampAxis(0.9, magnitude: .nan) == 0, "a NaN magnitude zeroes every axis")
    check(AIPolicy.clampMagnitude(-1) == 0 && AIPolicy.clampMagnitude(2) == 1 && AIPolicy.clampMagnitude(.nan) == 0,
          "clampMagnitude stays in 0...1")

    // 主题名
    check(AIPolicy.isValidTopicName("/SmartDashboard/X") && !AIPolicy.isValidTopicName("X")
          && !AIPolicy.isValidTopicName("/a b") && !AIPolicy.isValidTopicName("/a\u{1B}b")
          && !AIPolicy.isValidTopicName("/" + String(repeating: "x", count: 300)),
          "topic names must be absolute, printable and bounded")
}

func aiPolicyHumanUpdateTests() {
    let authority = AIPolicyAuthority(policy: .preset(.simOnly))
    check(authority.current.level == .simOnly, "the authority starts with the given policy")

    // 放宽：机器人使能中一律拒绝，原策略不变
    var widened = AIPolicy.preset(.fullAccess)
    widened.guardrails.allowRealRobot = false
    guard case .rejected(let rejection) = authority.humanUpdate(to: widened, controlActive: true) else {
        check(false, "relaxing while control is active is rejected")
        return
    }
    check(rejection.reason == "policy_relaxation_requires_disabled" && rejection.missing == "robotDisabled",
          "the rejection says the robot must be disabled")
    check(authority.current.level == .simOnly, "a rejected update leaves the policy unchanged")

    guard case .applied(let none) = authority.humanUpdate(to: widened, controlActive: false) else {
        check(false, "relaxing while disabled is applied")
        return
    }
    check(none.isEmpty && authority.current.level == .fullAccess, "a relaxed policy applies with no required action")

    // 收紧：随时生效，使能中带回「立即失能」
    var narrowed = authority.current
    narrowed.guardrails.maxStickMagnitude = 0.5
    narrowed.guardrails.allowNT4Write = false
    guard case .applied(let whileActive) = authority.humanUpdate(to: narrowed, controlActive: true) else {
        check(false, "tightening while control is active is applied")
        return
    }
    check(Set(whileActive) == [.disableImmediately, .revokeLeases, .zeroVirtualInputs],
          "tightening while enabled requires an immediate disable (\(whileActive))")
    guard case .applied(let whileIdle) = authority.humanUpdate(to: AIPolicy.preset(.readOnly), controlActive: false) else {
        check(false, "tightening while idle is applied")
        return
    }
    check(Set(whileIdle) == [.revokeLeases, .zeroVirtualInputs], "tightening while idle does not ask for a disable (\(whileIdle))")
    guard case .applied(let unchanged) = authority.humanUpdate(to: authority.current, controlActive: true) else {
        check(false, "an identical policy is a no-op")
        return
    }
    check(unchanged.isEmpty, "an identical policy requires no action")

    // 改动清单：字段名与护栏一致，放宽与收紧分开列
    let change = AIPolicy.compare(from: .preset(.simOnly), to: .preset(.benchTuning))
    check(change.relaxed.contains("level"), "Bench-Tuning is a higher level than Sim-Only (\(change.relaxed))")
    check(change.tightened.contains("maxEnableDurationSeconds") && change.tightened.contains("maxStickMagnitude")
          && change.tightened.contains("allowedModes") && change.tightened.contains("nt4WritePrefixAllowlist"),
          "Bench-Tuning tightens duration, magnitude, modes and the write allowlist relative to Sim-Only (\(change.tightened))")
    let unlimited = AIPolicy.compare(from: .preset(.benchTuning), to: .preset(.simOnly))
    check(unlimited.relaxed.contains("nt4WritePrefixAllowlist") && !unlimited.tightened.contains("nt4WritePrefixAllowlist"),
          "an empty allowlist means unlimited, so reaching it is a relaxation")
    let pure = AIPolicy.compare(from: .preset(.benchTuning), to: .preset(.fullAccess))
    check(pure.isRelaxation && !pure.isTightening, "Full-Access vs Bench-Tuning only relaxes (\(pure.relaxed))")
    guard case .applied = AIPolicy.validateHumanUpdate(from: .preset(.benchTuning), to: .preset(.fullAccess), controlActive: false) else {
        check(false, "a pure relaxation is applied while disabled")
        return
    }
    guard case .rejected = AIPolicy.validateHumanUpdate(from: .preset(.benchTuning), to: .preset(.fullAccess), controlActive: true) else {
        check(false, "a pure relaxation is rejected while enabled")
        return
    }
    var mixedPolicy = AIPolicy.preset(.fullAccess)
    mixedPolicy.guardrails.allowNT4Write = false
    let mixed = AIPolicy.compare(from: .preset(.benchTuning), to: mixedPolicy)
    check(mixed.isRelaxation && mixed.isTightening, "a change can relax and tighten at once (\(mixed))")
    guard case .rejected = AIPolicy.validateHumanUpdate(from: .preset(.benchTuning), to: mixedPolicy, controlActive: true) else {
        check(false, "a mixed change counts as a relaxation")
        return
    }

    // AI 侧只有判定：权限从 simOnly 降回 off 之后，同一个动作立刻被拒
    _ = authority.humanUpdate(to: .default, controlActive: false)
    check(authority.current.level == .off && !authority.evaluate(.attach).isAllowed, "Off denies attach after tightening")
}

// MARK: 租约

func aiLeaseGuardTests() {
    let clock = AIManualClock()
    let healthy = SafetyGate.State(commConnected: true)
    let loop = aiLoopback()

    // Off / Read-Only：拿不到租约
    for policy in [AIPolicy.default, .headlessReadOnly] {
        let guardRail = AILeaseGuard(policy: policy, clock: clock)
        guard case .failure(let denial) = guardRail.requestLease(session: "s", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
            check(false, "no lease at \(policy.level.rawValue)")
            continue
        }
        check(denial.code == .deniedByPolicy, "no lease at \(policy.level.rawValue)")
    }

    // 续约（死人开关）：不续就到期
    let guardRail = AILeaseGuard(policy: .preset(.simOnly), clock: clock)
    guard case .success(let lease) = guardRail.requestLease(session: "session-a", mode: .teleop, target: loop, duration: 10, safety: healthy) else {
        check(false, "Sim-Only grants a 10 s lease on loopback")
        return
    }
    check(lease.renewalDeadline == 1 && lease.hardStopAt == 10 && lease.targetLoopback && lease.session == "session-a",
          "the lease carries renewal deadline, hard stop and target")
    check(guardRail.activeLease?.id == lease.id, "the lease is active")
    clock.advance(by: 0.5)
    guard case .success(let renewed) = guardRail.renew(leaseID: lease.id, session: "session-a") else {
        check(false, "renewing before the deadline works")
        return
    }
    check(renewed.renewalDeadline == 1.5, "renewal pushes the deadline forward (\(renewed.renewalDeadline))")
    guard case .failure = guardRail.renew(leaseID: lease.id, session: "someone-else") else {
        check(false, "another session cannot renew this lease")
        return
    }
    guard case .failure = guardRail.renew(leaseID: 99, session: "session-a") else {
        check(false, "an unknown lease cannot be renewed")
        return
    }
    guard case .failure(let second) = guardRail.requestLease(session: "session-b", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "a second lease is refused while one is active")
        return
    }
    check(second.code == .exceededLimit, "a second lease is EXCEEDED_LIMIT")

    // 续晚了：租约当场结束并返回 TIMEOUT_AUTO_DISABLED，不用等 pollDue
    clock.advance(by: 1.0)
    guard case .failure(let overdue) = guardRail.renew(leaseID: lease.id, session: "session-a") else {
        check(false, "renewing after the deadline fails")
        return
    }
    check(overdue.code == .timeoutAutoDisabled && overdue.reason == "lease_renewal_overdue",
          "a late renewal reports TIMEOUT_AUTO_DISABLED")
    check(guardRail.activeLease == nil, "a late renewal ends the lease")
    let expired = guardRail.drainEvents()
    check(expired.contains(.leaseExpired(leaseID: lease.id, session: "session-a")), "the expiry is reported (\(expired))")
    check(guardRail.drainEvents().isEmpty, "events are delivered once")
    guard case .failure(let gone) = guardRail.renew(leaseID: lease.id, session: "session-a") else {
        check(false, "renewing an ended lease fails")
        return
    }
    check(gone.code == .invalidArgument && gone.reason == "unknown_lease", "an ended lease is unknown")

    // 宿主定时推进时间（pollDue）也能让没人续的租约到期
    guard case .success(let polled) = guardRail.requestLease(session: "session-a", mode: .teleop, target: loop, duration: 10, safety: healthy) else {
        check(false, "a lease can be requested again")
        return
    }
    clock.advance(by: 1.0)
    guardRail.pollDue()
    check(guardRail.activeLease == nil, "pollDue expires an unrenewed lease")
    check(guardRail.drainEvents().contains(.leaseExpired(leaseID: polled.id, session: "session-a")), "pollDue reports the expiry")

    // 时长上限：超限的时长策略直接拒绝；批下来的租约到点就停，续约也续不过上限
    guard case .failure(let tooLong) = guardRail.requestLease(session: "s", mode: .teleop, target: loop, duration: 301, safety: healthy) else {
        check(false, "a duration above the configured maximum is refused")
        return
    }
    check(tooLong.code == .exceededLimit, "an over-long request is EXCEEDED_LIMIT")
    var shortPolicy = AIPolicy.preset(.simOnly)
    shortPolicy.guardrails.maxEnableDurationSeconds = 3
    let cappedGuard = AILeaseGuard(policy: shortPolicy, clock: clock)
    guard case .success(let capped) = cappedGuard.requestLease(session: "s", mode: .teleop, target: loop, duration: 3, safety: healthy) else {
        check(false, "a lease at the configured maximum is granted")
        return
    }
    check(capped.hardStopAt == capped.startedAt + 3, "the hard stop is the configured maximum")
    var renewals = 0
    var stopFailure: AIDenial?
    for _ in 0..<10 {
        clock.advance(by: 0.5)
        switch cappedGuard.renew(leaseID: capped.id, session: "s") {
        case .success: renewals += 1
        case .failure(let denial): stopFailure = denial
        }
        if stopFailure != nil { break }
    }
    check(renewals == 5, "renewal keeps the lease alive only until the hard stop (\(renewals) renewals)")
    check(stopFailure?.code == .timeoutAutoDisabled && stopFailure?.reason == "enable_duration_limit_reached",
          "renewing at the hard stop reports TIMEOUT_AUTO_DISABLED (\(String(describing: stopFailure)))")
    check(cappedGuard.drainEvents().contains(.leaseMaxDurationReached(leaseID: capped.id, session: "s")), "the hard stop is reported")

    // 安全门：没连接就不发
    guard case .failure(let gate) = guardRail.requestLease(session: "session-c", mode: .teleop, target: loop, duration: 5,
                                                            safety: SafetyGate.State(commConnected: false)) else {
        check(false, "the safety gate refuses without a robot connection")
        return
    }
    check(gate.code == .blockedBySafetyGate, "the safety gate reports BLOCKED_BY_SAFETY_GATE")
    guard case .failure(let estop) = guardRail.requestLease(session: "session-c", mode: .teleop, target: loop, duration: 5,
                                                             safety: SafetyGate.State(commConnected: true, estopEngaged: true)) else {
        check(false, "the safety gate refuses while e-stop is engaged")
        return
    }
    check(estop.code == .blockedBySafetyGate, "e-stop reports BLOCKED_BY_SAFETY_GATE")

    // 释放与撤销
    guard case .success(let released) = guardRail.requestLease(session: "session-c", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "a lease can be requested after the safety gate refusals")
        return
    }
    check(!guardRail.release(leaseID: released.id, session: "other"), "only the holder can release")
    check(guardRail.release(leaseID: released.id, session: "session-c"), "the holder releases")
    check(guardRail.drainEvents().contains(.leaseReleased(leaseID: released.id, session: "session-c")), "the release is reported")

    guard case .success(let revoked) = guardRail.requestLease(session: "session-c", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "a lease can be requested again after a release")
        return
    }
    guardRail.revokeLease(code: .abortedByHuman)
    check(guardRail.activeLease == nil, "revoking ends the lease")
    check(guardRail.drainEvents().contains(.leaseRevoked(leaseID: revoked.id, session: "session-c", code: .abortedByHuman)),
          "the revocation carries the reason")

    // 空闲撤权：一段时间没有被接受的指令，档位回落到 Read-Only
    var idlePolicy = AIPolicy.preset(.simOnly)
    idlePolicy.guardrails.idleRevokeSeconds = 2
    let idler = AILeaseGuard(policy: idlePolicy, clock: clock)
    idler.noteActivity()
    clock.advance(by: 1)
    idler.pollDue()
    check(idler.effectiveLevel == .simOnly, "still Sim-Only one second after activity")
    idler.noteActivity()
    clock.advance(by: 1)
    idler.pollDue()
    check(idler.effectiveLevel == .simOnly, "activity resets the idle timer")
    clock.advance(by: 1.1)
    idler.pollDue()
    check(idler.effectiveLevel == .readOnly, "idle for longer than idleRevokeSeconds falls back to Read-Only")
    check(idler.drainEvents().contains(.idleRevoked(from: .simOnly, to: .readOnly)), "the downgrade is reported")
    check(idler.configuredLevel == .simOnly, "the configured level is unchanged by an idle downgrade")
    guard case .failure = idler.requestLease(session: "s", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "no lease after the idle downgrade")
        return
    }
    idler.noteActivity()
    check(idler.effectiveLevel == .readOnly, "activity does not undo an idle downgrade")
    idler.applyPolicy(idlePolicy)
    check(idler.effectiveLevel == .simOnly, "a human policy update restores the level")

    // 重试风暴熔断：窗口内被拒太多次，之后一律 RATE_LIMITED，冷却后恢复
    let breaker = AILeaseGuard(policy: .preset(.simOnly), clock: clock)
    _ = breaker.drainEvents()
    for attempt in 1...5 {
        guard case .failure(let denial) = breaker.requestLease(session: "storm", mode: .teleop, target: realTarget(), duration: 5, safety: healthy) else {
            check(false, "a real robot is denied under Sim-Only (attempt \(attempt))")
            return
        }
        check(denial.code == .deniedByPolicy, "the denial itself is still DENIED_BY_POLICY on attempt \(attempt)")
    }
    check(breaker.summary().breakerRejectionsInWindow == 5, "five rejections are counted")
    guard case .failure(let tripped) = breaker.requestLease(session: "storm", mode: .teleop, target: realTarget(), duration: 5, safety: healthy) else {
        check(false, "the sixth rejection trips the breaker")
        return
    }
    check(tripped.code == .deniedByPolicy && breaker.drainEvents().contains { event in
        if case .breakerTripped = event { return true }
        return false
    }, "the sixth rejection trips the breaker and reports it")
    guard case .failure(let cooling) = breaker.requestLease(session: "storm", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "a valid request is refused during the cooldown")
        return
    }
    check(cooling.code == .rateLimited && cooling.reason == "circuit_breaker_cooldown", "the cooldown answers RATE_LIMITED")
    clock.advance(by: 29)
    breaker.pollDue()
    guard case .failure = breaker.requestLease(session: "storm", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "still cooling one second before the cooldown ends")
        return
    }
    clock.advance(by: 1.1)
    breaker.pollDue()
    guard case .success = breaker.requestLease(session: "storm", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "requests are accepted again after the cooldown")
        return
    }
    let recovered = breaker.drainEvents()
    check(recovered.contains { if case .breakerCooldownEnded = $0 { return true }; return false }, "the end of the cooldown is reported")

    // 复位之后：单次被拒不会熔断
    _ = breaker.release(leaseID: breaker.activeLease?.id ?? 0, session: "storm")
    _ = breaker.drainEvents()
    guard case .failure = breaker.requestLease(session: "storm", mode: .teleop, target: realTarget(), duration: 5, safety: healthy) else {
        check(false, "a lone rejection after the reset")
        return
    }
    guard case .success = breaker.requestLease(session: "storm", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "a single rejection after the reset does not trip the breaker")
        return
    }
    check(!breaker.drainEvents().contains { if case .breakerTripped = $0 { return true }; return false },
          "no breaker event after a single rejection")

    // 半开：熔断、冷却结束后，第一条请求又被拒，立刻重新熔断
    _ = breaker.release(leaseID: breaker.activeLease?.id ?? 0, session: "storm")
    _ = breaker.drainEvents()
    for attempt in 1...6 {
        guard case .failure = breaker.requestLease(session: "storm", mode: .teleop, target: realTarget(), duration: 5, safety: healthy) else {
            check(false, "rejection number \(attempt) of the second storm")
            return
        }
    }
    _ = breaker.drainEvents()
    clock.advance(by: 30.5)
    breaker.pollDue()
    guard case .failure(let halfOpen) = breaker.requestLease(session: "storm", mode: .teleop, target: realTarget(), duration: 5, safety: healthy) else {
        check(false, "half-open: the first request after the cooldown is denied")
        return
    }
    check(halfOpen.code == .deniedByPolicy, "half-open: the denial itself is still DENIED_BY_POLICY")
    let retrip = breaker.drainEvents()
    check(retrip.contains { if case .breakerTripped = $0 { return true }; return false }, "half-open: one rejection trips again (\(retrip))")
    guard case .failure(let again) = breaker.requestLease(session: "storm", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "half-open: the breaker is cooling again")
        return
    }
    check(again.code == .rateLimited, "half-open: a valid request gets RATE_LIMITED")
    clock.advance(by: 30.5)
    breaker.pollDue()
    guard case .success(let afterReset) = breaker.requestLease(session: "storm", mode: .teleop, target: loop, duration: 5, safety: healthy) else {
        check(false, "a valid request succeeds after the second cooldown")
        return
    }
    let reset = breaker.drainEvents()
    check(reset.contains { if case .breakerReset = $0 { return true }; return false }, "a success after the cooldown resets the breaker (\(reset))")
    _ = breaker.release(leaseID: afterReset.id, session: "storm")

    // 收紧策略撤销在途租约
    let tightener = AILeaseGuard(policy: .preset(.simOnly), clock: clock)
    guard case .success(let live) = tightener.requestLease(session: "s", mode: .teleop, target: loop, duration: 30, safety: healthy) else {
        check(false, "a lease for the tightening test")
        return
    }
    tightener.applyPolicy(.preset(.readOnly), requiredActions: [.revokeLeases])
    check(tightener.activeLease == nil, "tightening the policy revokes the lease")
    check(tightener.drainEvents().contains(.leaseRevoked(leaseID: live.id, session: "s", code: .deniedByPolicy)), "the revocation is reported")
    check(tightener.configuredLevel == .readOnly && tightener.summary().effectiveLevel == .readOnly, "the guard follows the new policy")
}

private func realTarget() -> AIPolicyTarget { AIPolicyTarget(host: "10.0.0.2") }

// MARK: 输入仲裁

func aiInputArbitratorTests() {
    let clock = AIManualClock()
    var policy = AIPolicy.preset(.simOnly)
    let loop = aiLoopback()
    let arbitrator = AIInputArbitrator(policy: { policy }, target: { loop }, clock: clock, inputTTL: 0.5)
    let denied = AIPolicy.preset(.readOnly)
    policy = denied
    guard case .denied(let refusal) = arbitrator.inject(slot: 0, axes: [0.5]) else {
        check(false, "Read-Only refuses virtual input")
        return
    }
    check(refusal.code == .deniedByPolicy, "virtual input is denied under Read-Only")
    check(arbitrator.current().isNeutral, "nothing is stored after a refusal")
    policy = .preset(.simOnly)
    guard case .denied(let badSlot) = arbitrator.inject(slot: 6, axes: [0.5]) else {
        check(false, "slot 6 does not exist")
        return
    }
    check(badSlot.code == .invalidArgument, "an out-of-range slot is INVALID_ARGUMENT")
    check(!aiApplied(arbitrator.inject(slot: -1, axes: [1])), "a negative slot is refused")

    // 注入、限幅、TTL
    guard case .applied = arbitrator.inject(slot: 0, axes: [0.5, -2, .nan, .infinity, 0.25], buttons: 0b101, povs: [-1, 90, 400]) else {
        check(false, "Sim-Only accepts input in slot 0")
        return
    }
    let state = arbitrator.current()
    check(state.slots[0].axes == [0.5, -1, 0, 0, 0.25], "axes are clipped and non-finite values zeroed (\(state.slots[0].axes))")
    check(state.slots[0].buttons == 0b101, "buttons pass through")
    check(state.slots[0].povs == [-1, 90, -1], "POV values outside 0...359 become -1 (\(state.slots[0].povs))")
    check(state.slots[1].isNeutral, "other slots stay neutral")
    check(!state.isNeutral, "the state is not neutral")
    policy.guardrails.maxStickMagnitude = 0.25
    check(arbitrator.current().slots[0].axes == [0.25, -0.25, 0, 0, 0.25], "a tightened magnitude applies on the next read")
    policy = .preset(.simOnly)
    clock.advance(by: 0.4)
    check(!arbitrator.current().isNeutral, "input is still live before the TTL")
    clock.advance(by: 0.2)
    check(arbitrator.current().isNeutral, "input expires after the TTL")
    clock.advance(by: 1)
    check(arbitrator.current().isNeutral, "input stays neutral")

    // 每次读取都按当下的策略裁剪：策略收紧后读出来就是零
_ =     arbitrator.inject(slot: 1, axes: [0.9])
    policy = denied
    check(arbitrator.current().isNeutral, "a policy that no longer allows input zeroes it on read")
    policy = .preset(.simOnly)
    check(arbitrator.current().isNeutral, "the zeroed state stays zero after the policy is restored")
_ =     arbitrator.inject(slot: 2, axes: [0.3])
    check(arbitrator.clear(), "clear() reports that values were present")
    check(!arbitrator.clear() && arbitrator.current().isNeutral, "clear() is idempotent")

    // 人工打断：立即归零，带明确状态
_ =     arbitrator.inject(slot: 0, axes: [0.7])
    arbitrator.setHuman(.physicalInput, active: true)
    check(arbitrator.isInterrupted && arbitrator.interruption?.kind == .physicalInput, "physical input interrupts")
    check(arbitrator.current().isNeutral, "interruption zeroes everything")
    guard case .interrupted(let by) = arbitrator.inject(slot: 0, axes: [0.7]) else {
        check(false, "injection is refused while interrupted")
        return
    }
    check(by == .physicalInput, "the refusal names the interruption")
    arbitrator.setHuman(.physicalInput, active: false)
    check(!arbitrator.isInterrupted, "releasing physical input ends the interruption")
    check(aiApplied(arbitrator.inject(slot: 0, axes: [0.7])), "input is accepted again")

    // 急停与切断是锁存的：信号消失也不解除
    arbitrator.setHuman(.estop, active: true)
    arbitrator.setHuman(.estop, active: false)
    check(arbitrator.isInterrupted && arbitrator.interruption?.kind == .estop, "e-stop stays latched")
    check(AIInputArbitrator.HumanInterruptionKind.estop.isLatched && !AIInputArbitrator.HumanInterruptionKind.humanPause.isLatched,
          "only e-stop and cut-off latch")
    arbitrator.setHuman(.humanPause, active: true)
    check(arbitrator.interruption?.kind == .estop, "e-stop outranks a pause")
    arbitrator.clearLatch(.estop)
    check(arbitrator.interruption?.kind == .humanPause, "clearing the e-stop latch reveals the pause underneath")
    arbitrator.clearLatch(.humanPause)
    check(arbitrator.interruption?.kind == .humanPause, "clearLatch ignores non-latching events")
    arbitrator.setHuman(.humanPause, active: false)
    check(!arbitrator.isInterrupted, "a pause can be released")
    arbitrator.setHuman(.cutOff, active: true)
    check(arbitrator.interruption?.kind == .cutOff, "cut-off interrupts")
    check(arbitrator.setHuman(.cutOff, active: false).contains(.cutOff), "cut-off ignores an inactive report")
    arbitrator.clearLatch(.cutOff)
    check(!arbitrator.isInterrupted, "cut-off clears through clearLatch")

    // 没有连接目标时不能注入
    let detached = AIInputArbitrator(policy: { .preset(.simOnly) }, target: { AIPolicyTarget(host: "") }, clock: clock)
    guard case .denied = detached.inject(slot: 0, axes: [1]) else {
        check(false, "no target means no input")
        return
    }

    // 摇杆与整体状态的边界
    check(AIVirtualJoystick(axes: [1], buttons: 1, povs: [0]).isNeutral == false && AIVirtualJoystick.neutral.isNeutral,
          "joystick neutrality")
    check(AIVirtualJoystick.sanitizedPOV(-1) == -1 && AIVirtualJoystick.sanitizedPOV(0) == 0
          && AIVirtualJoystick.sanitizedPOV(359) == 359 && AIVirtualJoystick.sanitizedPOV(360) == -1
          && AIVirtualJoystick.sanitizedPOV(Int32.min) == -1, "POV sanitisation")
_ =     arbitrator.inject(AIVirtualJoystick(axes: Array(repeating: 0.4, count: 40)), into: 0)
    check(arbitrator.current().slots[0].axes.count == AIVirtualJoystick.maximumAxes, "axes are capped at 12")
    let json = arbitrator.current().json
    check(json["neutral"].boolValue == false && json["activeSlots"].arrayValue?.count == 1
          && json["activeSlots"][0]["axes"].arrayValue?.count == AIVirtualJoystick.maximumAxes,
          "the state serialises only the active slots (\(AIJSON.encodeToString(json).prefix(60)))")
    check(AIInputArbitrator.defaultInputTTL == 0.5 && AIInputArbitrator.maximumInputTTL == 2, "TTL defaults")
    let clampedTTL = AIInputArbitrator(policy: { policy }, target: { loop }, clock: clock, inputTTL: 99)
_ =     clampedTTL.inject(slot: 0, axes: [1])
    clock.advance(by: 2.5)
    check(clampedTTL.current().isNeutral, "the TTL can never exceed 2 s")
}

// MARK: 不可信数据

func aiUntrustedDataTests() {
    let escaped = AIUntrustedData("ok\u{1B}[31mred\u{1B}[0m", source: .robotConsoleStdout)
    check(escaped.text == "ok\\u001B[31mred\\u001B[0m", "terminal escape sequences are made visible (\(escaped.text))")
    let bidi = AIUntrustedData("a\u{202E}b\u{200B}c\u{FEFF}d\u{2066}e", source: .nt4String)
    check(bidi.text == "a\\u202Eb\\u200Bc\\uFEFFd\\u2066e", "bidi and zero-width characters are made visible (\(bidi.text))")
    let newlines = AIUntrustedData("line1\r\nline2\rlone\ttab\n", source: .robotConsoleStderr)
    check(newlines.text == "line1\nline2\\u000Dlone\ttab\n", "CRLF folds to LF, a lone CR is escaped, tab and LF stay")
    check(AIUntrustedData("\u{7F}\u{9B}\u{85}", source: .nt4Topic).text == "\\u007F\\u009B\\u0085", "DEL and C1 controls are escaped")
    check(AIUntrustedData("plain 中文 émoji 🤖", source: .canDiagnostic).text == "plain 中文 émoji 🤖", "ordinary text passes unchanged")

    // 截断：按 UTF-8 字符边界
    let long = String(repeating: "中", count: 100)
    let truncated = AIUntrustedData(long, source: .robotConsoleStdout, maximumBytes: 10)
    check(truncated.truncated && truncated.text == "中中中" && truncated.originalByteCount == 300,
          "truncation lands on a character boundary (\(truncated.text.utf8.count) bytes)")
    check(!AIUntrustedData("ok", source: .nt4String, maximumBytes: 4096).truncated, "short text is not truncated")
    let capped = AIUntrustedData(String(repeating: "x", count: 100_000), source: .nt4String, maximumBytes: 1_000_000)
    check(capped.text.utf8.count == AIUntrustedData.absoluteMaximumBytes, "the per-field ceiling cannot be raised past 64 KiB")
    check(AIUntrustedData(long, source: .nt4String, maximumBytes: 0).text.isEmpty, "a zero budget cannot fit a multi-byte character")
    check(!AIUntrustedData("", source: .nt4String).truncated, "empty text is not truncated")
    let raw = AIUntrustedData(bytes: [0x61, 0xFF, 0x62], source: .canDiagnostic)
    check(raw.text.hasPrefix("a") && raw.text.hasSuffix("b") && raw.text.count == 3, "invalid UTF-8 decodes with a replacement character")
    check(raw.originalByteCount == 3, "byte input counts the raw bytes")

    // 封装形状
    let wrapped = AIUntrustedData("value\u{1B}", source: .nt4String, maximumBytes: 4)
    let json = wrapped.json
    check(json["untrusted"].boolValue == true && json["source"].stringValue == "nt4.string", "untrusted flag and source are present")
    check(json["truncated"].boolValue == true && json["originalByteCount"].intValue == 6 && json["text"].stringValue == "valu",
          "the wrapper reports truncation and the original size (\(json))")
    for source in AIUntrustedData.Source.allCases {
        let encoded = AIUntrustedData("x", source: source).json
        check(AIUntrustedData(json: encoded) == AIUntrustedData("x", source: source), "\(source.rawValue) round-trips")
        check(encoded["source"].stringValue == source.rawValue, "\(source.rawValue) keeps its wire name")
    }
    check(AIUntrustedData(json: ["untrusted": false, "source": "nt4.string", "text": "x"]) == nil, "a wrapper without untrusted: true is rejected")
    check(AIUntrustedData(json: ["untrusted": true, "source": "made.up", "text": "x"]) == nil, "an unknown source is rejected")
    check(AIUntrustedData(json: ["untrusted": true, "source": "nt4.string", "text": "x"]) != nil, "a minimal wrapper is accepted")
    let reescaped = AIUntrustedData(json: ["untrusted": true, "source": "nt4.string", "text": "a\u{1B}b"])
    check(reescaped?.text == "a\\u001Bb", "text is re-escaped when it comes back from a frame")

    // 辅助函数
    check(AIUntrustedData.sanitizedText("ab\u{1B}cd", maximumBytes: 4) == "ab", "sanitizedText stops before an escape it cannot fit")
    check(AIUntrustedData.sanitizedText("ab\u{1B}cd", maximumBytes: 40) == "ab\\u001Bcd", "sanitizedText escapes control characters")
    check(AIUntrustedData.escapeControlCharacters(in: "a\u{0}b\u{9B}c\td") == "a\\u0000b\\u009Bc\td", "escapeControlCharacters keeps tabs")
    let roundTripped = try? AIJSON.decode(AIJSON.encodeToString(["v": wrapped.json]))
    check(roundTripped?["v"]["text"].stringValue == "valu", "the wrapper survives the JSON codec")
}

// MARK: 审计

func aiAuditLogTests() {
    do {
        try aiAuditLogBody()
    } catch {
        // 测试体中途抛错也算失败。以前这里用 try? 吞掉：重开非空日志一失败，后面一整段断言被静默跳过，
        // 套件照样报通过（#159 就是这样漏过去的）。
        check(false, "the audit log test body ran to the end (\(error))")
    }
}

/// 建一条悬空符号链接（目标不存在）。建不出来（平台不给权限）时返回 false，调用方据此跳过对应断言。
private func aiMakeDanglingLink(_ link: URL, to target: URL) -> Bool {
    try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    return AISafePath.isSymbolicLink(link) && !FileManager.default.fileExists(atPath: target.path)
}

private func aiIsSymlinkRejection(_ error: Error?) -> Bool {
    if case .symbolicLinkRejected? = error as? AIAuditLog.Failure { return true }
    return false
}

private final class AIPathProbeBox: @unchecked Sendable {
    private let condition = NSCondition()
    private var stored: (contained: Bool, elapsed: TimeInterval)?

    func finish(contained: Bool, elapsed: TimeInterval) {
        condition.lock()
        stored = (contained, elapsed)
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeout: TimeInterval) -> (contained: Bool, elapsed: TimeInterval)? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while stored == nil, condition.wait(until: deadline) {}
        return stored
    }
}

/// contained 按解析符号链接之后的位置判断，子路径还不存在时也一样（#167）。
/// 根目录和子路径的写法可以不同：一边经由指向根目录的链接来写，另一边按真实位置写。
/// Foundation 的 resolvingSymlinksInPath 只认整条都存在的路径，不存在的子路径以前一个链接也不解析：
/// 于是「在根内」的路径被判成「不在根内」；链接指向根目录之外时反过来，不存在的路径被判成「在根内」。
func aiSafePathTests() {
    let manager = FileManager.default
    let root = aiTempDirectory("safe-path")
    let outside = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-outside", isDirectory: true)
    defer {
        try? manager.removeItem(at: root)
        try? manager.removeItem(at: outside)
    }
    func spellings(_ child: URL, _ root: URL) -> String {
        "\(AISafePath.canonicalURL(child).path) in \(AISafePath.canonicalURL(root).path)"
    }
    let real = root.appendingPathComponent("real", isDirectory: true)
    aiMakeDirectory(real)
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try? manager.createSymbolicLink(at: alias, withDestinationURL: real)
    guard AISafePath.isSymbolicLink(alias) else {
        check(true, "a symbolic link to a directory cannot be created on this platform; the containment checks through links are skipped")
        return
    }
    let missing = "a/b/c.txt"

    // 子路径还不存在：根目录经由链接写、子路径按真实位置写，或者反过来
    check(AISafePath.contained(real.appendingPathComponent(missing), within: real),
          "a missing path below the root itself is contained (\(spellings(real.appendingPathComponent(missing), real)))")
    check(AISafePath.contained(alias.appendingPathComponent(missing), within: real),
          "a missing path spelled through a link to the root is contained in the root (\(spellings(alias.appendingPathComponent(missing), real)))")
    check(AISafePath.contained(real.appendingPathComponent(missing), within: alias),
          "a missing path below the root is contained when the root is spelled through a link (\(spellings(real.appendingPathComponent(missing), alias)))")
    check(AISafePath.contained(alias.appendingPathComponent(missing), within: alias),
          "a missing path is contained when both sides are spelled through a link (\(spellings(alias.appendingPathComponent(missing), alias)))")

    // 文件存在时本来就对，别改坏
    let existing = real.appendingPathComponent("exists.txt")
    try? Data("x".utf8).write(to: existing)
    check(AISafePath.contained(alias.appendingPathComponent("exists.txt"), within: real)
          && AISafePath.contained(existing, within: alias),
          "an existing file is contained whichever way the two sides are spelled")

    // 链接指向根目录之外：经它往下的路径还不存在，也不算在根内
    aiMakeDirectory(outside)
    let escaping = real.appendingPathComponent("escape", isDirectory: true)
    try? manager.createSymbolicLink(at: escaping, withDestinationURL: outside)
    if AISafePath.isSymbolicLink(escaping) {
        check(!AISafePath.contained(escaping.appendingPathComponent(missing), within: real),
              "a missing path under a link that leads outside the root is not contained (\(spellings(escaping.appendingPathComponent(missing), real)))")
        try? Data("x".utf8).write(to: outside.appendingPathComponent("exists.txt"))
        check(!AISafePath.contained(escaping.appendingPathComponent("exists.txt"), within: real),
              "an existing file under a link that leads outside the root is not contained")
    } else {
        check(true, "a second symbolic link cannot be created on this platform; the checks through a link out of the root are skipped")
    }

    // 悬空链接：目标还不存在，链接本身在根目录里。经它往下的路径按链接指向的位置算，不按链接所在的位置算
    let dangling = real.appendingPathComponent("dangling", isDirectory: true)
    if aiMakeDanglingLink(dangling, to: outside.appendingPathComponent("not-yet")) {
        check(!AISafePath.contained(dangling.appendingPathComponent(missing), within: real),
              "a missing path under a dangling link inside the root is not contained (\(spellings(dangling.appendingPathComponent(missing), real)))")
        check(!AISafePath.contained(dangling, within: real),
              "a dangling link inside the root is judged by where it points (\(spellings(dangling, real)))")
    } else {
        check(true, "a dangling symbolic link cannot be created on this platform; the dangling-link checks are skipped")
    }

    // 悬空链接经「指向根外的目录链接」够到，它的相对目标里带 ..（#172）。
    // 输入路径里没有 ..。以前父目录先不解析，链接目录名和 .. 被按写法抵消，根外的位置被算回根内。
    // 布景照原单：root/escape 指向 outside/sub，outside/sub/dangling_rel 指向 ../nonexistent_secret.txt
    func samePlace(_ left: URL, _ right: URL) -> Bool {
        #if os(Windows)
        return left.path.lowercased() == right.path.lowercased()
        #else
        return left.path == right.path
        #endif
    }
    let tree = root.appendingPathComponent("tree", isDirectory: true)
    let treeRoot = tree.appendingPathComponent("root", isDirectory: true)
    let treeOutside = tree.appendingPathComponent("outside", isDirectory: true)
    let outsideSub = treeOutside.appendingPathComponent("sub", isDirectory: true)
    let innerDirectory = treeRoot.appendingPathComponent("inner", isDirectory: true)
    var nestedLinks = false
    do {
        try manager.createDirectory(at: outsideSub, withIntermediateDirectories: true)
        try manager.createDirectory(at: innerDirectory, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: treeRoot.appendingPathComponent("escape"), withDestinationURL: outsideSub)
        try manager.createSymbolicLink(atPath: outsideSub.path + "/dangling_rel",
                                        withDestinationPath: "../nonexistent_secret.txt")
        // 对照用的两条：相对目标带 ..，但落在根内
        try manager.createSymbolicLink(atPath: innerDirectory.path + "/dangling_up", withDestinationPath: "../inside.txt")
        try manager.createSymbolicLink(at: treeRoot.appendingPathComponent("alias"), withDestinationURL: innerDirectory)
        try manager.createSymbolicLink(atPath: innerDirectory.path + "/dangling_rel", withDestinationPath: "../inside2.txt")
        nestedLinks = AISafePath.isSymbolicLink(treeRoot.appendingPathComponent("escape"))
            && AISafePath.isSymbolicLink(outsideSub.appendingPathComponent("dangling_rel"))
            && AISafePath.isSymbolicLink(innerDirectory.appendingPathComponent("dangling_up"))
            && AISafePath.isSymbolicLink(treeRoot.appendingPathComponent("alias"))
            && AISafePath.isSymbolicLink(innerDirectory.appendingPathComponent("dangling_rel"))
    } catch {
        nestedLinks = false
    }
    // 输入路径自己带 ..、不涉及链接：.. 退到写法上的上一级
    let plainRoot = tree.appendingPathComponent("plain", isDirectory: true)
    try? manager.createDirectory(at: plainRoot.appendingPathComponent("inner"), withIntermediateDirectories: true)
    let plain = plainRoot.appendingPathComponent("inner/../plain.txt")
    check(samePlace(AISafePath.canonicalURL(plain), AISafePath.canonicalURL(plainRoot.appendingPathComponent("plain.txt")))
          && AISafePath.contained(plain, within: plainRoot),
          ".. in a path without links goes up one level (\(AISafePath.canonicalURL(plain).path))")
    if nestedLinks {
        let input = treeRoot.appendingPathComponent("escape/dangling_rel")
        let expected = treeOutside.appendingPathComponent("nonexistent_secret.txt")
        let canonical = AISafePath.canonicalURL(input)
        check(canonical.lastPathComponent == "nonexistent_secret.txt"
              && samePlace(canonical.deletingLastPathComponent(), AISafePath.canonicalURL(treeOutside)),
              "a relative dangling link reached through a link out of the root resolves next to that outside directory (\(canonical.path))")
        check(samePlace(canonical, AISafePath.canonicalURL(expected)),
              "its canonical location is outside/nonexistent_secret.txt (\(canonical.path))")
        check(AISafePath.contained(input, within: treeOutside),
              "the location is inside the outside directory, not inside the root (\(canonical.path))")
        check(!AISafePath.contained(input, within: treeRoot),
              "a dangling link with .. behind a link out of the root is not contained (\(canonical.path) in \(AISafePath.canonicalURL(treeRoot).path))")
        check(!AISafePath.contained(input.appendingPathComponent("deeper.txt"), within: treeRoot),
              "a missing path below that dangling link is not contained either")

        // 对照：相对目标带 ..、但留在根内的，判定不变
        let upward = innerDirectory.appendingPathComponent("dangling_up")
        check(AISafePath.contained(upward, within: treeRoot)
              && samePlace(AISafePath.canonicalURL(upward), AISafePath.canonicalURL(treeRoot.appendingPathComponent("inside.txt"))),
              "a relative dangling link whose .. stays inside the root is still contained (\(AISafePath.canonicalURL(upward).path))")
        let throughAlias = treeRoot.appendingPathComponent("alias/dangling_rel")
        check(AISafePath.contained(throughAlias, within: treeRoot)
              && samePlace(AISafePath.canonicalURL(throughAlias), AISafePath.canonicalURL(treeRoot.appendingPathComponent("inside2.txt"))),
              "the same through a link to a directory inside the root (\(AISafePath.canonicalURL(throughAlias).path))")

        // 输入路径自己带 ..，.. 紧跟在链接后面（#181）。
        // macOS 与 Linux 先解析链接、再从链接指向的位置退级。以前 .. 先按写法抵消，叶子还不存在时根外的位置被算回根内。
        // Windows 相反：打开路径时先按写法消掉 ..，再处理链接（实测 Windows 11：root\escape\..\x 打开的是 root\x）。
        // 按写法抵消就是那边的真实落点。两边各按各自系统的落点断言。
        func lands(_ spelling: String, at expected: String, insideRoot: Bool, _ label: String,
                   file: StaticString = #file, line: UInt = #line) {
            let input = treeRoot.appendingPathComponent(spelling)
            let canonical = AISafePath.canonicalURL(input)
            check(samePlace(canonical, AISafePath.canonicalURL(tree.appendingPathComponent(expected)))
                  && AISafePath.contained(input, within: treeRoot) == insideRoot,
                  "\(label) (\(canonical.path))", file: file, line: line)
        }
        #if os(Windows)
        lands("escape/../new.txt", at: "root/new.txt", insideRoot: true,
              ".. after a link is folded before the link is followed")
        // 两个链接各跟一个 .. 也一样：都按写法抵消，哪个链接都不跟随（实测 Windows 11：alias\..\escape\..\x 打开的是 root\x）
        lands("alias/../escape/../new.txt", at: "root/new.txt", insideRoot: true,
              "every .. is folded against the spelling; neither link is followed")
        #else
        lands("escape/../new.txt", at: "outside/new.txt", insideRoot: false,
              ".. behind a link out of the root goes up from where the link points")
        check(AISafePath.contained(treeRoot.appendingPathComponent("escape/../new.txt"), within: treeOutside),
              "the same path is inside the outside directory")
        // 中间隔一级根内的链接目录：第一个 .. 退到 root，经 escape 出去，第二个 .. 退到 outside
        lands("alias/../escape/../new.txt", at: "outside/new.txt", insideRoot: false,
              "every .. goes up from the location reached so far, not from the spelling")
        // 叶子已经存在时本来就对，别改坏
        try? Data("x".utf8).write(to: treeOutside.appendingPathComponent("exists-outside.txt"))
        lands("escape/../exists-outside.txt", at: "outside/exists-outside.txt", insideRoot: false,
              ".. behind a link out of the root resolves the same when the leaf exists")
        // 只有 ..：解析到链接指向的目录的上一级
        let onlyUp = treeRoot.appendingPathComponent("escape/..")
        check(samePlace(AISafePath.canonicalURL(onlyUp), AISafePath.canonicalURL(treeOutside)),
              "a path ending in .. behind a link out of the root is the parent of where the link points (\(AISafePath.canonicalURL(onlyUp).path))")
        check(AISafePath.contained(outsideSub.appendingPathComponent("new.txt"), within: onlyUp),
              "a path below the outside directory is inside a root spelled with .. behind a link")
        check(!AISafePath.contained(treeRoot.appendingPathComponent("leaf.txt"), within: onlyUp),
              "a path inside the tree root is not inside that root")
        #endif

        // 链接套链接再跟 ..：outside/sub/back → root/alias → root/inner。
        // macOS 与 Linux 上 .. 从 root/inner 退到 root，叶子落回根内；再多一个 .. 才出到 tree。
        // 以前按写法抵消成 escape/leaf.txt：前者被判成根外，后者被判成根内。
        try? manager.createSymbolicLink(at: outsideSub.appendingPathComponent("back"), withDestinationURL: treeRoot.appendingPathComponent("alias"))
        if AISafePath.isSymbolicLink(outsideSub.appendingPathComponent("back")) {
            #if os(Windows)
            lands("escape/back/../leaf.txt", at: "outside/sub/leaf.txt", insideRoot: false,
                  "the same behind a chain of links")
            lands("escape/back/../../new.txt", at: "root/new.txt", insideRoot: true,
                  "two .. behind a chain of links leave the root itself")
            #else
            lands("escape/back/../leaf.txt", at: "root/leaf.txt", insideRoot: true,
                  ".. behind a chain of links goes up from where the chain ends, back inside the root")
            lands("escape/back/../../new.txt", at: "new.txt", insideRoot: false,
                  "a second .. behind that chain leaves the root one level above it")
            #endif
        } else {
            check(true, "a link chain cannot be created on this platform; the checks through a chain of links are skipped")
        }

        // 悬空链接的目标串自己带 ..，.. 前面那一级是链接（#189）。输入路径里没有 ..。
        // macOS 与 Linux：目标串里的 .. 同样从链接指向的位置往上退。以前接上目标串之后先按写法抵消，
        // outside/newdir/x.txt 被算成 root/newdir/x.txt，判成在根内。
        // Windows：先按写法消掉 ..，再处理链接，目标串 escape\..\newdir 落在 root\newdir（实测），现有行为是对的。
        try? manager.createSymbolicLink(atPath: treeRoot.appendingPathComponent("hop").path, withDestinationPath: "escape/../newdir")
        if AISafePath.isSymbolicLink(treeRoot.appendingPathComponent("hop")) {
            #if os(Windows)
            lands("hop/x.txt", at: "root/newdir/x.txt", insideRoot: true,
                  ".. inside the target of a dangling link is folded before the link in it is followed")
            #else
            lands("hop/x.txt", at: "outside/newdir/x.txt", insideRoot: false,
                  ".. inside the target of a dangling link goes up from where the link in it points")
            #endif
            // 绝对目标串里带 ..，走的是同一段里的另一条分支
            try? manager.createSymbolicLink(atPath: treeRoot.appendingPathComponent("hop-absolute").path,
                                            withDestinationPath: treeRoot.path + "/escape/../newdir")
            if AISafePath.isSymbolicLink(treeRoot.appendingPathComponent("hop-absolute")) {
                #if os(Windows)
                lands("hop-absolute/x.txt", at: "root/newdir/x.txt", insideRoot: true,
                      "the same when the target is absolute")
                #else
                lands("hop-absolute/x.txt", at: "outside/newdir/x.txt", insideRoot: false,
                      "the same when the target is absolute")
                #endif
            } else {
                check(true, "a link with an absolute target cannot be created on this platform; that check is skipped")
            }
            #if !os(Windows)
            // 目标存在时整条路径存在，交给 Foundation 解析，本来就对，别改坏
            try? manager.createDirectory(at: treeOutside.appendingPathComponent("existing"), withIntermediateDirectories: true)
            try? manager.createSymbolicLink(atPath: treeRoot.appendingPathComponent("hop-existing").path,
                                            withDestinationPath: "escape/../existing")
            if AISafePath.isSymbolicLink(treeRoot.appendingPathComponent("hop-existing")) {
                lands("hop-existing/x.txt", at: "outside/existing/x.txt", insideRoot: false,
                      ".. inside the target of a link resolves the same when that target exists")
            } else {
                check(true, "a link to an existing target cannot be created on this platform; that check is skipped")
            }
            #endif
        } else {
            check(true, "a dangling link cannot be created on this platform; the checks through it are skipped")
        }
    } else {
        check(true, "the links for the relative dangling-link case cannot be created on this platform; those checks are skipped")
    }

    // #204：目标里的 .. 让同一层解析分出两条递归。结果必须在有界时间内返回，而且不能按未解析的原路径放行。
    let bomb = real.appendingPathComponent("bomb")
    try? manager.createSymbolicLink(atPath: bomb.path, withDestinationPath: "bomb/../bomb")
    if AISafePath.isSymbolicLink(bomb) {
        let probe = AIPathProbeBox()
        Thread.detachNewThread {
            let started = DispatchTime.now().uptimeNanoseconds
            let contained = AISafePath.contained(bomb, within: real)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
            probe.finish(contained: contained, elapsed: elapsed)
        }
        if let outcome = probe.wait(timeout: 0.5) {
            check(!outcome.contained && outcome.elapsed < 0.5,
                  "a self-referential dangling link fails closed in milliseconds (\(outcome.elapsed)s, contained=\(outcome.contained))")
        } else {
            check(false, "a self-referential dangling link returns within 500 ms")
        }
    } else {
        check(true, "a self-referential symbolic link cannot be created on this platform; its bounded-return check is skipped")
    }

    // 64 层仍按真实目标判断；第 65 层严格拒绝，不能落到原路径后误判为根内。
    let chain = real.appendingPathComponent("chain", isDirectory: true)
    aiMakeDirectory(chain)
    var chainMade = true
    for index in 0...64 {
        let target = index == 64 ? "missing.txt" : String(format: "link%02d", index + 1)
        let link = chain.appendingPathComponent(String(format: "link%02d", index))
        do {
            try manager.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        } catch {
            chainMade = false
            break
        }
    }
    if chainMade {
        check(AISafePath.contained(chain.appendingPathComponent("link01"), within: chain),
              "a 64-link chain to a missing file inside the root remains contained")
        check(!AISafePath.contained(chain.appendingPathComponent("link00"), within: chain),
              "a 65-link chain fails closed instead of escaping or hanging")
    } else {
        check(true, "a 65-link chain cannot be created on this platform; its depth checks are skipped")
    }

    #if os(Windows)
    // Windows 打开路径时去掉组件末尾的点：带点的写法打开的是同一个目录。根目录用带点的写法写，子路径还不存在
    let dotted = URL(fileURLWithPath: root.path + ".", isDirectory: true)
    if manager.fileExists(atPath: dotted.path) {
        let dottedChild = URL(fileURLWithPath: dotted.path + "/" + missing)
        check(AISafePath.contained(dottedChild, within: root),
              "a missing path under a dotted spelling of the root is contained in the root (\(spellings(dottedChild, root)))")
        check(AISafePath.contained(real.appendingPathComponent(missing), within: dotted),
              "a missing path below the root is contained when the root is spelled with a trailing dot (\(spellings(real.appendingPathComponent(missing), dotted)))")
    } else {
        check(true, "a trailing dot is not folded into the name on this platform; the dotted-root checks are skipped")
    }
    #endif
}

func aiAuditLogReopenTests() {
    do {
        try aiAuditLogReopenBody()
    } catch {
        check(false, "the audit log reopen test body ran to the end (\(error))")
    }
}

/// #159：非空日志关闭后要能重开并接着编号；指向不存在目标的符号链接在三处写入路径上都要被拒绝。
private func aiAuditLogReopenBody() throws {
    let root = aiTempDirectory("audit-reopen")
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = FileManager.default

    // 重开一个非空的日志并接着写。只写打开的句柄读不了尾部，以前每次重启都报 cannot open。
    let continuing = root.appendingPathComponent("continuing", isDirectory: true)
    try manager.createDirectory(at: continuing, withIntermediateDirectories: true)
    var tick = Date(timeIntervalSince1970: 2_000)
    guard let first = try? AIAuditLog(directory: continuing, clock: { tick }) else {
        check(false, "a fresh audit log opens")
        return
    }
    first.append(session: "a", action: "one", decision: .allowed)
    tick = tick.addingTimeInterval(1)
    first.append(session: "a", action: "two", decision: .allowed)
    first.close()
    do {
        let second = try AIAuditLog(directory: continuing, clock: { tick })
        defer { second.close() }
        tick = tick.addingTimeInterval(1)
        check(second.append(session: "b", action: "three", decision: .allowed), "a reopened non-empty log accepts the next record")
        let continued = try second.read(AIAuditLog.Query(newestFirst: false))
        check(continued.map(\.sequence) == [1, 2, 3], "sequence numbers continue after a reopen (\(continued.map(\.sequence)))")
        check(continued.map(\.action) == ["one", "two", "three"] && continued.map(\.sessionID) == ["a", "a", "b"],
              "the records written before the reopen are intact")
        let onDisk = try Data(contentsOf: second.fileURL)
        check(try second.exportJSONL(AIAuditLog.Query(newestFirst: false)) == onDisk,
              "the file on disk holds exactly the exported records, with nothing lost or doubled at the seam")
    } catch {
        check(false, "a non-empty audit log reopens (\(error))")
    }
    // 第三次重开：序号继续递增，不会从头再来
    do {
        let third = try AIAuditLog(directory: continuing, clock: { tick })
        defer { third.close() }
        check(third.append(session: "c", action: "four", decision: .allowed), "a second reopen accepts the next record")
        let records = try third.read(AIAuditLog.Query(newestFirst: false))
        check(records.map(\.sequence) == [1, 2, 3, 4] && records.map(\.action) == ["one", "two", "three", "four"],
              "two reopens keep every record and keep the sequence strictly increasing (\(records.map(\.sequence)))")
    } catch {
        check(false, "the audit log reopens a second time (\(error))")
    }
    // 重开之前最后一条写了一半：续写的序号不与任何一条完整记录重复
    let torn = root.appendingPathComponent("torn", isDirectory: true)
    try manager.createDirectory(at: torn, withIntermediateDirectories: true)
    try Data("{\"seq\":7,\"time\":1,\"session\":\"a\",\"action\":\"x\",\"params\":null,\"decision\":\"allowed\"}\n{\"seq\":8,\"ti".utf8)
        .write(to: torn.appendingPathComponent(AIAuditLog.fileName))
    do {
        let healed = try AIAuditLog(directory: torn)
        defer { healed.close() }
        check(healed.append(session: "b", action: "next", decision: .allowed), "a log whose last line is torn still reopens")
        let healedRecords = try healed.read(AIAuditLog.Query(newestFirst: false))
        check(healedRecords.last?.sequence == 8 && healedRecords.count == 2,
              "the record after a torn line takes the sequence the torn line claimed (\(healedRecords.map(\.sequence)))")
    } catch {
        check(false, "a log with a torn last line reopens (\(error))")
    }

    // 悬空的符号链接：FileManager 眼里它「不存在」，先查存在性会把它当成还没有文件，跟着链接去目录外建目标
    let linkAtLog = root.appendingPathComponent("dangling").appendingPathComponent(AIAuditLog.fileName)
    let dangling = root.appendingPathComponent("dangling", isDirectory: true)
    try manager.createDirectory(at: dangling, withIntermediateDirectories: true)
    let target1 = root.appendingPathComponent("outside-target-1.jsonl")
    if aiMakeDanglingLink(linkAtLog, to: target1) {
        do {
            _ = try AIAuditLog(directory: dangling)
            check(false, "a dangling symbolic link at the audit file is rejected at open")
        } catch {
            check(aiIsSymlinkRejection(error), "a dangling symbolic link at the audit file is rejected as a symbolic link (\(error))")
        }
        check(!manager.fileExists(atPath: target1.path), "opening does not follow the dangling link to create its target")
        check(AISafePath.isSymbolicLink(linkAtLog), "the dangling link itself is left in place")
    } else {
        check(true, "a dangling symbolic link cannot be created on this platform; the dangling-link check at the audit file is skipped")
    }

    // 轮转备份的位置上是一条悬空链接：不轮转，记录照写，链接不被替换，目标不被建出来
    let rotating = root.appendingPathComponent("rotating-link", isDirectory: true)
    try manager.createDirectory(at: rotating, withIntermediateDirectories: true)
    let linkAtRotated = rotating.appendingPathComponent(AIAuditLog.rotatedFileName)
    let target2 = root.appendingPathComponent("outside-target-2.jsonl")
    if aiMakeDanglingLink(linkAtRotated, to: target2) {
        var small = AIAuditLog.Options()
        small.maximumFileBytes = 600
        guard let blocked = try? AIAuditLog(directory: rotating, options: small) else {
            check(false, "an audit log opens next to a dangling link in the rotated slot")
            return
        }
        defer { blocked.close() }
        var written = 0
        for index in 0..<40 where blocked.append(session: "s", action: "status", parameters: ["n": .int(Int64(index))], decision: .allowed) {
            written += 1
        }
        check(written == 40, "records keep being written when the rotated slot is a dangling link (\(written) of 40)")
        check(AISafePath.isSymbolicLink(linkAtRotated), "rotation does not replace a dangling link")
        check(!manager.fileExists(atPath: target2.path), "rotation does not follow the dangling link")
        check((try? blocked.read(AIAuditLog.Query(newestFirst: false)))?.count == 40, "no record is lost when rotation is blocked")
        check(aiIsSymlinkRejection(blocked.lastWriteFailure),
              "the blocked rotation is reported as a rejected symbolic link (\(String(describing: blocked.lastWriteFailure)))")
    } else {
        check(true, "a dangling symbolic link cannot be created on this platform; the dangling-link check at the rotated slot is skipped")
    }

    // 导出目标是一条悬空链接
    let source = root.appendingPathComponent("source", isDirectory: true)
    try manager.createDirectory(at: source, withIntermediateDirectories: true)
    guard let exported = try? AIAuditLog(directory: source) else {
        check(false, "an audit log opens for the export check")
        return
    }
    defer { exported.close() }
    exported.append(session: "s", action: "status", decision: .allowed)
    let linkAtExport = root.appendingPathComponent("export-dangling.jsonl")
    let target3 = root.appendingPathComponent("outside-target-3.jsonl")
    if aiMakeDanglingLink(linkAtExport, to: target3) {
        do {
            try exported.export(to: linkAtExport)
            check(false, "export(to:) refuses a dangling symbolic link as destination")
        } catch {
            check(aiIsSymlinkRejection(error), "export(to:) refuses a dangling symbolic link as a symbolic link (\(error))")
        }
        check(!manager.fileExists(atPath: target3.path), "export does not follow the dangling link to create its target")
        check(AISafePath.isSymbolicLink(linkAtExport), "the dangling destination link is left in place")
    } else {
        check(true, "a dangling symbolic link cannot be created on this platform; the dangling-link check at the export destination is skipped")
    }
}

private func aiAuditLogBody() throws {
    let root = aiTempDirectory("audit")
    defer { try? FileManager.default.removeItem(at: root) }

    // 目录必须存在
    let missing = root.appendingPathComponent("missing", isDirectory: true)
    check((try? AIAuditLog(directory: missing)) == nil, "the audit directory must exist")

    var now = Date(timeIntervalSince1970: 1_000)
    let directory = root.appendingPathComponent("log", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard let log = try? AIAuditLog(directory: directory, clock: { now }) else {
        check(false, "the audit log opens on an existing directory")
        return
    }
    for index in 1...6 {
        now = Date(timeIntervalSince1970: 1_000 + Double(index))
        let written = log.append(session: index % 2 == 0 ? "even" : "odd", action: index == 3 ? "estop_reset" : "status",
                                 parameters: ["n": .int(Int64(index))], decision: index == 3 ? .denied : .allowed,
                                 errorCode: index == 3 ? .methodNotFound : nil, reason: index == 3 ? "unknown_method" : nil)
        check(written, "record \(index) is written")
    }
    log.close()

    let reopened = try AIAuditLog(directory: directory, clock: { now })
    defer { reopened.close() }
    let all = try reopened.read(AIAuditLog.Query(newestFirst: false))
    check(all.count == 6, "six records are on disk (\(all.count))")
    check(all.map(\.sequence) == Array(1...6).map(Int64.init), "sequence numbers increase (\(all.map(\.sequence)))")
    let newestFirst = try reopened.read()
    check(newestFirst.first?.sequence == 6 && newestFirst.last?.sequence == 1, "the default order is newest first")
    let limited = try reopened.read(AIAuditLog.Query(limit: 2))
    check(limited.map(\.sequence) == [6, 5], "limit keeps the newest records")
    let window = try reopened.read(AIAuditLog.Query(since: Date(timeIntervalSince1970: 1_003), until: Date(timeIntervalSince1970: 1_005),
                                                     newestFirst: false))
    check(window.map(\.sequence) == [3, 4], "time filters select records 3 and 4 (\(window.map(\.sequence)))")
    let evens = try reopened.read(AIAuditLog.Query(newestFirst: false, session: "even"))
    check(evens.map(\.sequence) == [2, 4, 6], "the session filter works")
    let deniedRecord = all[2]
    check(deniedRecord.action == "estop_reset" && deniedRecord.decision == .denied && deniedRecord.errorCode == .methodNotFound
          && deniedRecord.reason == "unknown_method" && deniedRecord.parameters["n"].intValue == 3,
          "a denied action keeps its error code, reason and parameters")

    // 导出：一行一条合法 JSON，能原样读回
    let exported = try reopened.exportJSONL(AIAuditLog.Query(newestFirst: false))
    let lines = exported.split(separator: 0x0A)
    check(lines.count == 6 && exported.last == 0x0A, "export is one JSON object per line")
    let decoded = lines.compactMap { try? AIJSON.decode(Data($0)) }
    check(decoded.count == 6, "every exported line is valid JSON")
    check(decoded.compactMap { AIAuditRecord.fromJSON($0) }.map(\.sequence) == Array(1...6).map(Int64.init), "exported records round-trip")
    check(decoded[0]["seq"].intValue == 1 && decoded[0]["session"].stringValue == "odd" && decoded[0]["action"].stringValue == "status"
          && decoded[0]["decision"].stringValue == "allowed", "the exported shape has seq, time, session, action, decision")
    let destination = root.appendingPathComponent("export.jsonl")
    try reopened.export(AIAuditLog.Query(newestFirst: false), to: destination)
    check(try Data(contentsOf: destination) == exported, "export(to:) writes the same bytes")
    check((try? reopened.export(to: destination)) == nil, "export refuses to overwrite an existing file")
    #if !os(Windows)
    let link = root.appendingPathComponent("export-link.jsonl")
    try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
    check((try? reopened.export(to: link)) == nil, "export refuses a symbolic link as destination")
    #endif

    // 参数摘要有上限：进日志的自由文本不会无限长
    reopened.append(session: "s", action: "big", parameters: ["blob": .string(String(repeating: "x", count: 50_000))], decision: .allowed)
    let big = try reopened.read(AIAuditLog.Query(limit: 1))
    let parameterBytes = big.first.map { AIJSON.encodeToString($0.parameters).utf8.count } ?? -1
    check(parameterBytes > 0 && parameterBytes <= AIAuditRecord.defaultMaximumParameterBytes,
          "parameters are bounded in the log (\(parameterBytes) bytes)")
    // 上限管的是换完之后的整个值：包装的键，以及转义之后还会变长的内容，都算在里面（#164）
    let escapingBlob: AIJSON = ["blob": .string(String(repeating: "\"\\\u{1B}", count: 20_000))]
    reopened.append(session: "s", action: "big-escaped", parameters: escapingBlob, decision: .allowed)
    if let escapedDigest = try reopened.read(AIAuditLog.Query(limit: 1)).first {
        let escapedBytes = AIJSON.encodeToString(escapedDigest.parameters).utf8.count
        check(escapedBytes <= AIAuditRecord.defaultMaximumParameterBytes,
              "a digest that grows when it is escaped is still within the limit (\(escapedBytes) bytes)")
        check(escapedDigest.parameters["truncated"].boolValue == true
              && escapedDigest.parameters["originalBytes"].intValue == Int64(AIJSON.encodeToString(escapingBlob).utf8.count),
              "a truncated digest says so and keeps the original size (\(String(describing: escapedDigest.parameters["originalBytes"].intValue)))")
    } else {
        check(false, "the escaped digest is read back")
    }

    // 轮转：到量就换文件，磁盘上最多两份
    var tinyOptions = AIAuditLog.Options()
    tinyOptions.maximumFileBytes = 700
    let rotatingDirectory = root.appendingPathComponent("rotating", isDirectory: true)
    try? FileManager.default.createDirectory(at: rotatingDirectory, withIntermediateDirectories: true)
    guard let rotating = try? AIAuditLog(directory: rotatingDirectory, options: tinyOptions, clock: { now }) else {
        check(false, "a rotating log opens")
        return
    }
    for index in 0..<80 {
        rotating.append(session: "s\(index)", action: "status", parameters: ["n": .int(Int64(index)), "pad": .string(String(repeating: "p", count: 40))],
                      decision: .allowed)
    }
    rotating.close()
    check(FileManager.default.fileExists(atPath: rotating.rotatedFileURL.path), "a rotated file exists after enough writes")
    let kept = try AIAuditLog(directory: rotatingDirectory, options: tinyOptions, clock: { now }).read(AIAuditLog.Query(newestFirst: false))
    check(!kept.isEmpty && kept.count < 80 && kept.map(\.sequence) == kept.map(\.sequence).sorted(),
          "reading spans the rotated file and the live file in order (\(kept.count) records)")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: rotatingDirectory.path))?.sorted() ?? []
    check(names.allSatisfy { $0.hasPrefix("ai-audit") }, "only audit files live in the directory (\(names))")

    // 符号链接：审计文件不能是链接，否则别处的文件会被接上
    #if !os(Windows)
    let outside = root.appendingPathComponent("outside.jsonl")
    try? Data("keep".utf8).write(to: outside)
    let trapped = root.appendingPathComponent("trapped", isDirectory: true)
    try? FileManager.default.createDirectory(at: trapped, withIntermediateDirectories: true)
    try? FileManager.default.createSymbolicLink(at: trapped.appendingPathComponent(AIAuditLog.fileName), withDestinationURL: outside)
    let trappedLog = try? AIAuditLog(directory: trapped)
    check(trappedLog == nil, "an audit file that is a symbolic link is rejected at open")
    check(try Data(contentsOf: outside) == Data("keep".utf8), "the link target is left untouched")
    #endif

    // 路径工具
    let inner = root.appendingPathComponent("a/b/c.txt")
    check(AISafePath.contained(inner, within: root),
          "a path below the root is contained (\(AISafePath.canonicalURL(inner).path) in \(AISafePath.canonicalURL(root).path))")
    check(!AISafePath.contained(root, within: root), "the root itself is not strictly contained")
    let sibling = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-sibling/x")
    check(!AISafePath.contained(sibling, within: root), "a sibling with the same prefix is not contained")
    check(AISafePath.isDirectory(root) && !AISafePath.isRegularFile(root), "directory checks")
    #if !os(Windows)
    let alias = root.appendingPathComponent("alias")
    try? FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
    check(AISafePath.isSymbolicLink(alias), "a symbolic link is reported as a link")
    // isDirectory 只认路径本身，不跟随链接：指向目录的链接不算目录。这两条断言以前写成相反的期望，
    // 而且因为测试体在重开处就断了，从来没有执行到（#159）
    check(!AISafePath.isDirectory(alias), "a symbolic link to a directory is not reported as a directory")
    try? Data("x".utf8).write(to: directory.appendingPathComponent("x"))
    check(AISafePath.canonicalURL(root.appendingPathComponent("alias/x")).path.hasSuffix("/log/x"),
          "canonicalURL resolves links in front of an existing file")
    #endif
}

// MARK: 审计序号与桌面分页（#368）

/// 磁盘上保留的全部记录，按写入先后：先轮转备份、后当前文件，各自按行序。
/// 不经被测的读取接口，直接解码文件内容，给分页结果当对照。
private func aiAuditRecords(onDisk log: AIAuditLog) throws -> [AIAuditRecord] {
    var records: [AIAuditRecord] = []
    for url in [log.rotatedFileURL, log.fileURL] {
        records += try aiAuditRecords(in: url)
    }
    return records
}

private func aiAuditRecords(in url: URL) throws -> [AIAuditRecord] {
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    let data = try Data(contentsOf: url)
    return data.split(separator: 0x0A).compactMap { (try? AIJSON.decode(Data($0))).flatMap(AIAuditRecord.fromJSON) }
}

/// 序号从第一条到最后一条连续不断、各不相同
private func aiAuditSequencesContiguous(_ records: [AIAuditRecord]) -> Bool {
    // 首尾倒置（轮转之后新文件从更小的号开始）时区间本身就不成立，不能拿去构造范围
    guard let first = records.first?.sequence, let last = records.last?.sequence, first <= last else { return false }
    return records.map(\.sequence) == Array(first...last)
}

private struct AIAuditPageWalk {
    var records: [AIAuditRecord] = []
    /// 末页之前每一页回的 nextBefore，按页序
    var cursors: [Int64] = []
    var sizes: [Int] = []
    /// 导出的 JSONL 里解不出来的行数
    var undecodable = 0
    /// 取到页数上限还没见 nextBefore = null，或者游标没有落在本页第一条之前
    var unterminated = false
}

/// 从第一页起跟着 nextBefore 取到底。export 取逐页导出的 JSONL，否则取屏幕分页；每取完一页调一次 afterPage。
private func aiAuditWalkPages(_ log: AIAuditLog, limit: Int, export: Bool,
                              afterPage: (_ taken: Int) -> Void = { _ in }) throws -> AIAuditPageWalk {
    var walk = AIAuditPageWalk()
    var before: Int64? = nil
    // 除末页外每页至少 limit 条；按十万条记录算出页数上限
    for _ in 0..<max(16, 100_000 / limit) {
        let page = try log.desktopPage(before: before, limit: limit, export: export)
        let records: [AIAuditRecord]
        if export {
            let lines = (page["jsonl"].stringValue ?? "").split(separator: "\n", omittingEmptySubsequences: true)
            records = lines.compactMap { (try? AIJSON.decode(Data($0.utf8))).flatMap(AIAuditRecord.fromJSON) }
            walk.undecodable += lines.count - records.count
        } else {
            records = (page["records"].arrayValue ?? []).compactMap(AIAuditRecord.fromJSON)
        }
        walk.records += records
        walk.sizes.append(records.count)
        afterPage(walk.records.count)
        // nextBefore = null 是末页，到此为止。不是末页的话游标必须严格往前走，并且等于本页最后一条的序号
        guard let next = page["nextBefore"].intValue else { return walk }
        walk.cursors.append(next)
        guard next < (before ?? Int64.max), records.last?.sequence == next else { break }
        before = next
    }
    walk.unterminated = true
    return walk
}

/// 用六种页长各翻一遍：逐页取回的与 expected 逐条一致（条数、内容、次序），屏幕分页与逐页导出同一份数据，
/// 没有重复也没有遗漏。expected 是按分页应有的次序（新在前）排好的全部记录。
private func aiAuditCheckPaging(_ log: AIAuditLog, _ label: String, expected: [AIAuditRecord],
                                uniqueSequences: Bool = true) throws {
    for limit in [1, 2, 3, 5, 50, 100] {
        let screen = try aiAuditWalkPages(log, limit: limit, export: false)
        let export = try aiAuditWalkPages(log, limit: limit, export: true)
        let name = "\(label), limit \(limit)"
        check(!screen.unterminated && !export.unterminated,
              "\(name): following nextBefore reaches the last page (cursors \(screen.cursors))")
        check(screen.undecodable == 0 && export.undecodable == 0, "\(name): every exported line decodes")
        check(screen.records == export.records && screen.cursors == export.cursors,
              "\(name): the screen pages and the exported pages carry the same records in the same order")
        check(screen.records == expected,
              "\(name): page by page equals the records read at once, record for record (seq \(screen.records.map(\.sequence)) vs \(expected.map(\.sequence)))")
        let sequences = screen.records.map(\.sequence)
        check(!uniqueSequences || (sequences == sequences.sorted(by: >) && Set(sequences).count == sequences.count),
              "\(name): sequences come back strictly decreasing with no repeat (\(sequences))")
        check(!screen.sizes.isEmpty && screen.sizes.dropLast().allSatisfy { $0 >= limit }
              && screen.cursors.count == screen.sizes.count - 1,
              "\(name): every page but the last is full and the walk ends on the page that returns nextBefore = null (sizes \(screen.sizes))")
    }
}

/// #368：序号在追加、轮转、退出重开之间只增不减。轮转换的是文件，不是计数；重开时保留的两份文件都要看。
func aiAuditSequenceAcrossRotationTests() {
    do {
        try aiAuditSequenceAcrossRotationBody()
    } catch {
        check(false, "the audit sequence test body ran to the end (\(error))")
    }
}

private func aiAuditSequenceAcrossRotationBody() throws {
    let root = aiTempDirectory("audit-sequence")
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = FileManager.default
    func makeDirectory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    var tiny = AIAuditLog.Options()
    tiny.maximumFileBytes = 2_048
    var tick = Date(timeIntervalSince1970: 3_000)
    func append(_ log: AIAuditLog, _ action: String) -> Bool {
        tick = tick.addingTimeInterval(1)
        return log.append(session: "s", action: action, decision: .event)
    }

    // 照验收探针：上限 2048 字节，写到第一次轮转，再追加一条。以前这一条从 1 重新编号，与备份里的第一条重号
    let rotating = try makeDirectory("rotate")
    let log = try AIAuditLog(directory: rotating, options: tiny, clock: { tick })
    defer { log.close() }
    var written = 0
    while !manager.fileExists(atPath: log.rotatedFileURL.path), written < 2_000 {
        written += 1
        guard append(log, "event-\(written)") else {
            check(false, "record event-\(written) is written before the first rotation")
            return
        }
    }
    guard manager.fileExists(atPath: log.rotatedFileURL.path), append(log, "after-rotation") else {
        check(false, "the log reaches its first rotation and accepts the next record")
        return
    }
    let firstRotation = try aiAuditRecords(onDisk: log)
    check(firstRotation.map(\.sequence) == Array(1...Int64(firstRotation.count)),
          "sequences continue across the first rotation instead of starting over at 1 (\(firstRotation.map(\.sequence)))")
    check(firstRotation.count == written + 1,
          "the record that triggers the rotation opens the new file (\(firstRotation.count) records, \(written) appends before the extra one)")

    // 同一个进程里接着轮转：每换一次文件，新文件的第一条接着上一个文件的最后一条往下编
    for index in 1...150 {
        guard append(log, "more-\(index)") else {
            check(false, "record more-\(index) is written")
            return
        }
    }
    let afterMany = try aiAuditRecords(onDisk: log)
    check(aiAuditSequencesContiguous(afterMany) && afterMany.count > 2,
          "sequences stay unique and contiguous across repeated rotations (\(afterMany.first?.sequence ?? 0)…\(afterMany.last?.sequence ?? 0), \(afterMany.count) records)")
    let rotated = try aiAuditRecords(in: log.rotatedFileURL)
    let live = try aiAuditRecords(in: log.fileURL)
    check(aiAuditSequencesContiguous(rotated) && aiAuditSequencesContiguous(live)
          && live.first?.sequence == rotated.last.map { $0.sequence + 1 },
          "the live file continues the rotated file's numbering (\(rotated.first?.sequence ?? 0)…\(rotated.last?.sequence ?? 0), then \(live.first?.sequence ?? 0)…\(live.last?.sequence ?? 0))")
    let retainedNames = (try manager.contentsOfDirectory(atPath: rotating.path)).filter {
        $0 == AIAuditLog.rotatedFileName || $0 == AIAuditLog.fileName
    }.sorted()
    check(retainedNames == [AIAuditLog.rotatedFileName, AIAuditLog.fileName],
          "rotation still keeps exactly two JSONL files alongside the lock metadata")
    let sizes = [log.rotatedFileURL, log.fileURL].map { (try? manager.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value ?? -1 }
    check(sizes.allSatisfy { $0 > 0 && $0 <= tiny.maximumFileBytes }, "each file stays within the size limit (\(sizes))")

    // 轮转之后退出重开，再写够轮转两次的量，再退出重开：每一轮之后序号都接着上一轮
    log.close()
    var expected = afterMany.last?.sequence ?? 0
    var instance = try AIAuditLog(directory: rotating, options: tiny, clock: { tick })
    defer { instance.close() }
    for round in 0..<3 {
        for index in 1...60 {
            expected += 1
            guard append(instance, "round-\(round)-\(index)") else {
                check(false, "round \(round) record \(index) is written")
                return
            }
        }
        instance.close()
        instance = try AIAuditLog(directory: rotating, options: tiny, clock: { tick })
        expected += 1
        guard append(instance, "after-reopen-\(round)") else {
            check(false, "a reopened log accepts a record (round \(round))")
            return
        }
        let afterReopen = try aiAuditRecords(onDisk: instance)
        check(afterReopen.last?.sequence == expected && aiAuditSequencesContiguous(afterReopen),
              "after reopen \(round) the sequence continues past both files (\(afterReopen.first?.sequence ?? 0)…\(afterReopen.last?.sequence ?? 0), expected \(expected))")
    }
    instance.close()

    // 旧版本留下的现场用真实日志生成，写法逐字节一致：先在另一份目录里写够条数，再拷到目标目录
    func seeded(_ name: String, _ count: Int, _ prefix: String) throws -> Data {
        let directory = try makeDirectory(name)
        let seed = try AIAuditLog(directory: directory, clock: { tick })
        for index in 1...count { _ = append(seed, "\(prefix)-\(index)") }
        seed.close()
        return try Data(contentsOf: seed.fileURL)
    }
    /// 摆出轮转之后的目录：backup 放在备份的位置，live 放在当前文件（nil = 当前文件不存在）
    func laidOut(_ name: String, backup: Data, live: Data?) throws -> URL {
        let directory = try makeDirectory(name)
        try backup.write(to: directory.appendingPathComponent(AIAuditLog.rotatedFileName))
        if let live { try live.write(to: directory.appendingPathComponent(AIAuditLog.fileName)) }
        return directory
    }
    let backup = try seeded("seed-backup", 21, "backup")

    // 轮转刚完成、下一条还没写进程就退出了：当前文件是空的（改名之后新文件还没建出来就退出时连文件都没有）。
    // 以前重开只看当前文件，序号回到 1，与备份里的 21 条全部重号
    for (name, empty) in [("empty-live", Data()), ("missing-live", nil)] {
        let recovered = try AIAuditLog(directory: try laidOut(name, backup: backup, live: empty), options: tiny, clock: { tick })
        defer { recovered.close() }
        guard append(recovered, "after-crash") else {
            check(false, "\(name): the log reopens and accepts a record")
            continue
        }
        let records = try aiAuditRecords(onDisk: recovered)
        check(records.map(\.sequence) == Array(1...22),
              "\(name): the sequence resumes past the backup instead of starting over (\(records.map(\.sequence)))")
    }

    // 旧版本轮转后从 1 重编留下的重号：备份 1…21，当前文件 1…3。既有记录一个字节不动，新记录接着 22 往下编
    let legacyLive = try seeded("seed-legacy-live", 3, "live")
    let repaired = try AIAuditLog(directory: try laidOut("legacy", backup: backup, live: legacyLive), options: tiny, clock: { tick })
    defer { repaired.close() }
    guard append(repaired, "after-legacy"), append(repaired, "after-legacy-2") else {
        check(false, "a log left with duplicate sequences by an earlier version reopens")
        return
    }
    let repairedRecords = try aiAuditRecords(onDisk: repaired)
    check(repairedRecords.map(\.sequence) == Array(1...21) + [1, 2, 3, 22, 23],
          "new records continue past the highest sequence in both files (\(repairedRecords.map(\.sequence)))")
    check(try Data(contentsOf: repaired.rotatedFileURL) == backup, "the rotated file is left byte for byte as it was")
    check(try Data(contentsOf: repaired.fileURL).starts(with: legacyLive), "records already in the live file are not rewritten")

    // 轮转之后当前文件的最后一条写了一半：续写的序号不与任何一条完整记录重复
    let tornLine = "{\"seq\":22,\"time\":3001,\"session\":\"s\",\"action\":\"torn\",\"params\":null,\"decision\":\"event\"}\n{\"seq\":23,\"ti"
    let torn = try AIAuditLog(directory: try laidOut("torn", backup: backup, live: Data(tornLine.utf8)), clock: { tick })
    defer { torn.close() }
    guard append(torn, "after-torn") else {
        check(false, "a log whose last line is torn reopens")
        return
    }
    let tornRecords = try aiAuditRecords(onDisk: torn)
    check(tornRecords.last?.sequence == 23 && tornRecords.map(\.sequence).count == Set(tornRecords.map(\.sequence)).count,
          "the record after a torn line takes the sequence the torn line claimed (\(tornRecords.map(\.sequence)))")

    // 备份的最后一条是残行、当前文件是空的：残行占着的那个号不再分给新记录
    let tornBackup = Data(backup.prefix(backup.count - 12))
    let tornBackupLog = try AIAuditLog(directory: try laidOut("torn-backup", backup: tornBackup, live: Data()), clock: { tick })
    defer { tornBackupLog.close() }
    if append(tornBackupLog, "after-torn-backup") {
        let records = try aiAuditRecords(onDisk: tornBackupLog)
        check(records.count == 21 && records.last?.sequence == 22,
              "a torn last line in the backup keeps its number reserved (\(records.map(\.sequence)))")
    } else {
        check(false, "a log with a torn last line in its backup reopens")
    }
}

/// #368 顺带核对的边界：写盘失败、轮转被挡、并发追加与文件权限下，序号都不重号、不回退。
func aiAuditSequenceBoundariesTests() {
    do {
        try aiAuditSequenceBoundariesBody()
    } catch {
        check(false, "the audit sequence boundary test body ran to the end (\(error))")
    }
}

private final class AIAuditRefusals: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private func aiAuditSequenceBoundariesBody() throws {
    let root = aiTempDirectory("audit-sequence-boundaries")
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = FileManager.default
    func makeDirectory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    var tick = Date(timeIntervalSince1970: 4_000)
    func append(_ log: AIAuditLog, _ action: String) -> Bool {
        tick = tick.addingTimeInterval(1)
        return log.append(session: "s", action: action, decision: .event)
    }

    // 写盘失败：分出去的序号不复用。失败的记录不在盘上，同一次运行里后面的记录不会与它同号
    let closed = try AIAuditLog(directory: try makeDirectory("write-failure"), clock: { tick })
    defer { closed.close() }
    _ = append(closed, "one")
    closed.close()
    var failed = AIAuditRecord(sequence: 0, timestamp: Date(timeIntervalSince1970: 0), sessionID: "s", action: "failed",
                               parameters: .null, decision: .event, errorCode: nil, reason: nil)
    check(!closed.append(&failed) && failed.sequence == 2 && !closed.isWriteHealthy,
          "an append after the log was closed fails and still takes a sequence")
    failed.action = "failed-again"
    check(!closed.append(&failed) && failed.sequence == 3 && closed.lastWriteFailure == .cannotOpen(closed.fileURL.path),
          "the next failed append takes the next sequence (\(String(describing: closed.lastWriteFailure)))")
    check(try aiAuditRecords(onDisk: closed).map(\.sequence) == [1], "the failed records are not on disk")

    // 并发追加：桌面宿主从控制环、IPC 和界面几条线程往同一份日志写。分号与写盘在同一把锁里，盘上的序号按写入次序连续
    let concurrent = try AIAuditLog(directory: try makeDirectory("concurrent"), clock: { tick })
    defer { concurrent.close() }
    let refusals = AIAuditRefusals()
    let threads = 8
    let perThread = 40
    let group = DispatchGroup()
    for thread in 0..<threads {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for index in 0..<perThread
            where !concurrent.append(session: "t\(thread)", action: "t\(thread)-\(index)", decision: .event) {
                refusals.add()
            }
            group.leave()
        }
    }
    check(group.wait(timeout: .now() + 30) == .success, "concurrent appends all return")
    let concurrentRecords = try aiAuditRecords(onDisk: concurrent)
    check(refusals.value == 0 && concurrentRecords.map(\.sequence) == Array(1...Int64(threads * perThread)),
          "concurrent appends get every sequence exactly once, in the order the records reached the disk (\(concurrentRecords.count) records)")

    #if !os(Windows)
    // 轮转被挡住（目录只读，改不了名）：记录照写进当前文件，宁可超出上限；序号接着往下编
    var tiny = AIAuditLog.Options()
    tiny.maximumFileBytes = 2_048
    let blockedDirectory = try makeDirectory("blocked")
    let blocked = try AIAuditLog(directory: blockedDirectory, options: tiny, clock: { tick })
    defer {
        blocked.close()
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blockedDirectory.path)
    }
    try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blockedDirectory.path)
    for index in 1...40 { _ = append(blocked, "blocked-\(index)") }
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blockedDirectory.path)
    let blockedRecords = try aiAuditRecords(onDisk: blocked)
    if manager.fileExists(atPath: blocked.rotatedFileURL.path) {
        check(true, "a read-only directory does not block rotation on this platform; the blocked-rotation checks are skipped")
    } else {
        check(blockedRecords.count == 40 && aiAuditSequencesContiguous(blockedRecords),
              "records keep being written with increasing sequences while rotation is blocked (\(blockedRecords.count) records)")
        check(blocked.lastWriteFailure != nil && !blocked.isWriteHealthy,
              "the blocked rotation is reported so the host fails closed (\(String(describing: blocked.lastWriteFailure)))")
        let liveSize = (try? manager.attributesOfItem(atPath: blocked.fileURL.path)[.size] as? NSNumber)?.int64Value ?? -1
        check(liveSize > tiny.maximumFileBytes, "the live file grows past the limit instead of dropping records (\(liveSize) bytes)")
        blocked.close()
        let afterBlocked = try AIAuditLog(directory: blockedDirectory, options: tiny, clock: { tick })
        defer { afterBlocked.close() }
        let reopened: [AIAuditRecord] = append(afterBlocked, "after-blocked") ? try aiAuditRecords(onDisk: afterBlocked) : []
        check(reopened.count == 41 && aiAuditSequencesContiguous(reopened),
              "the sequence continues after a reopen that follows a blocked rotation (\(reopened.first?.sequence ?? 0)…\(reopened.last?.sequence ?? 0), \(reopened.count) records)")
    }

    // 文件权限：轮转出来的备份与新文件一样只有属主可读写
    let rotating = try AIAuditLog(directory: try makeDirectory("permissions"), options: tiny, clock: { tick })
    defer { rotating.close() }
    var permissionRecords = 0
    while !manager.fileExists(atPath: rotating.rotatedFileURL.path), permissionRecords < 2_000 {
        permissionRecords += 1
        _ = append(rotating, "permission-\(permissionRecords)")
    }
    check(manager.fileExists(atPath: rotating.rotatedFileURL.path), "the permission fixture reaches a rotation")
    let modes = try [rotating.rotatedFileURL, rotating.fileURL].map { url in
        (try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int).map { String(format: "%o", $0) } ?? "?"
    }
    check(modes == ["600", "600"], "the rotated and the live file are owner-only (\(modes))")
    #endif
}

/// #368 顺带核对的整数边界：序号用到 Int64 上限之后不能再编。最后那个号还能分出去，之后拒写；不崩溃，也不回绕去重号。
/// 单独成一个套件：修复前的代码在这里整数溢出，整个测试进程都会被带走。
func aiAuditSequenceExhaustedTests() {
    do {
        try aiAuditSequenceExhaustedBody()
    } catch {
        check(false, "the audit sequence limit test body ran to the end (\(error))")
    }
}

private func aiAuditSequenceExhaustedBody() throws {
    let root = aiTempDirectory("audit-sequence-limit")
    defer { try? FileManager.default.removeItem(at: root) }
    func laidOut(_ name: String, backup: Int64?, live: Int64?) throws -> URL {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func line(_ sequence: Int64) -> Data {
            Data("{\"seq\":\(sequence),\"time\":1,\"session\":\"a\",\"action\":\"x\",\"params\":null,\"decision\":\"allowed\"}\n".utf8)
        }
        if let backup { try line(backup).write(to: directory.appendingPathComponent(AIAuditLog.rotatedFileName)) }
        if let live { try line(live).write(to: directory.appendingPathComponent(AIAuditLog.fileName)) }
        return directory
    }
    let zero = Date(timeIntervalSince1970: 0)

    // 备份里已经用到倒数第二个号，当前文件是空的
    let nearLimit = try AIAuditLog(directory: try laidOut("near-limit", backup: Int64.max - 1, live: nil), clock: { zero })
    defer { nearLimit.close() }
    var last = AIAuditRecord(sequence: 0, timestamp: zero, sessionID: "b", action: "last", parameters: .null,
                             decision: .allowed, errorCode: nil, reason: nil)
    check(nearLimit.append(&last) && last.sequence == Int64.max, "the largest sequence can still be assigned")
    var refused = last
    check(!nearLimit.append(&refused) && nearLimit.lastWriteFailure == .cannotWrite("sequence_exhausted") && !nearLimit.isWriteHealthy,
          "an exhausted sequence refuses the record and is reported as a write failure (\(String(describing: nearLimit.lastWriteFailure)))")
    check(try aiAuditRecords(onDisk: nearLimit).map(\.sequence) == [Int64.max - 1, Int64.max], "nothing is written past the largest sequence")

    // 最大那个号已经在盘上：重开后第一条就拒写。在备份里、在当前文件里都一样
    let atLimit = try AIAuditLog(directory: try laidOut("at-limit", backup: Int64.max, live: nil), clock: { zero })
    defer { atLimit.close() }
    check(!atLimit.isWriteHealthy && atLimit.lastWriteFailure == .cannotWrite("sequence_exhausted"),
          "a log that already used the largest sequence reports itself unhealthy as soon as it opens (\(String(describing: atLimit.lastWriteFailure)))")
    check(!atLimit.append(session: "b", action: "next", decision: .allowed)
              && atLimit.lastWriteFailure == .cannotWrite("sequence_exhausted"),
          "and refuses the next record (\(String(describing: atLimit.lastWriteFailure)))")
    check(try aiAuditRecords(onDisk: atLimit).map(\.sequence) == [Int64.max], "the refused record is not on disk")
    let atLimitLive = try AIAuditLog(directory: try laidOut("at-limit-live", backup: nil, live: Int64.max), clock: { zero })
    defer { atLimitLive.close() }
    check(!atLimitLive.append(session: "b", action: "next", decision: .allowed), "the same when the largest sequence sits in the live file")
}

/// #368：桌面分页按排他游标取。逐页取回的与一次性读回的逐条一致，屏幕分页与逐页导出同一份数据。
func aiAuditDesktopPagingTests() {
    do {
        try aiAuditDesktopPagingBody()
    } catch {
        check(false, "the audit desktop paging test body ran to the end (\(error))")
    }
}

private func aiAuditDesktopPagingBody() throws {
    let root = aiTempDirectory("audit-paging")
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = FileManager.default
    func makeDirectory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    var tiny = AIAuditLog.Options()
    tiny.maximumFileBytes = 2_048
    var tick = Date(timeIntervalSince1970: 5_000)
    func append(_ log: AIAuditLog, _ action: String, advance: Bool = true) -> Bool {
        if advance { tick = tick.addingTimeInterval(1) }
        return log.append(session: "s", action: action, decision: .event)
    }
    /// 时钟单调时，一次性读取按墙钟排出来的次序就是分页的次序；校时回拨之后两者不同，改按写入先后的倒序对照
    func checkPaging(_ log: AIAuditLog, _ label: String, byTime: Bool = true) throws {
        let expected = byTime ? try log.read() : Array(try aiAuditRecords(onDisk: log).reversed())
        try aiAuditCheckPaging(log, label, expected: expected)
    }

    let log = try AIAuditLog(directory: try makeDirectory("log"), options: tiny, clock: { tick })
    defer { log.close() }

    for index in 1...7 { _ = append(log, "plain-\(index)") }
    try checkPaging(log, "before any rotation")

    var written = 7
    while !manager.fileExists(atPath: log.rotatedFileURL.path), written < 500 {
        written += 1
        _ = append(log, "plain-\(written)")
    }
    check(manager.fileExists(atPath: log.rotatedFileURL.path), "the paging fixture reaches its first rotation")
    // 触发轮转的那一条在换文件之前就领了号，落在新文件里不重号；旧版本从下一条开始重号。照验收单的步骤再追加一条。
    written += 1
    _ = append(log, "plain-\(written)")
    try checkPaging(log, "around the first rotation")

    for index in 1...150 { _ = append(log, "bulk-\(index)") }
    try checkPaging(log, "after repeated rotations")

    log.close()
    let reopened = try AIAuditLog(directory: log.directory, options: tiny, clock: { tick })
    defer { reopened.close() }
    for index in 1...5 { _ = append(reopened, "reopened-\(index)") }
    try checkPaging(reopened, "after a reopen that follows rotations")

    // 时间戳相同：全部同一条时间，次序只看序号
    for index in 1...30 { _ = append(reopened, "same-time-\(index)", advance: false) }
    try checkPaging(reopened, "with identical timestamps")

    // 校时回拨：时间越写越早，分页照样按序号走
    for index in 1...12 {
        tick = tick.addingTimeInterval(-10)
        _ = append(reopened, "clock-back-\(index)", advance: false)
    }
    let newestFirst = Array(try aiAuditRecords(onDisk: reopened).reversed())
    check(try reopened.read() != newestFirst, "after the clock is set back the wall-clock order differs from the write order")
    try checkPaging(reopened, "after the clock is set back", byTime: false)

    // 翻页途中写进新记录（这份日志不轮转）：已经翻过的页不受影响，逐页取回的恰好是开始翻页时盘上的那一些
    let steady = try AIAuditLog(directory: try makeDirectory("during"), clock: { tick })
    defer { steady.close() }
    for index in 1...40 { _ = append(steady, "steady-\(index)") }
    var added = 0
    for export in [false, true] {
        let atStart = try aiAuditRecords(onDisk: steady)
        let walk = try aiAuditWalkPages(steady, limit: 3, export: export) { _ in
            added += 1
            _ = append(steady, "during-\(added)", advance: false)
        }
        check(!walk.unterminated && walk.records == Array(atStart.reversed()),
              "records written while paging (export \(export)) do not disturb the pages (seq \(walk.records.map(\.sequence).prefix(6))…)")
    }
    let during = try aiAuditRecords(onDisk: steady)
    check(during.count == 40 + added && Array(during.prefix(40)).map(\.action) == (1...40).map { "steady-\($0)" }
              && aiAuditSequencesContiguous(during),
          "the records written while paging come after the others and keep the sequence contiguous (\(during.count) records)")
    try checkPaging(steady, "after records were written during paging")

    // 翻页途中既有新记录又有轮转：翻过的页不受影响；还没翻到的部分只少掉已经被轮转掉的旧记录。不重复、不乱序，每条都真实存在过
    let beforeRotating = try aiAuditRecords(onDisk: reopened)
    var stamped: [AIAuditRecord] = []
    let rotating = try aiAuditWalkPages(reopened, limit: 3, export: false) { _ in
        var record = AIAuditRecord(sequence: 0, timestamp: tick, sessionID: "s", action: "rotating-\(stamped.count + 1)",
                                   parameters: .null, decision: .event, errorCode: nil, reason: nil)
        _ = reopened.append(&record)
        stamped.append(record)
    }
    let universe = Set((beforeRotating + stamped).map { $0.json.description })
    let served = rotating.records.map { $0.json.description }
    check(!rotating.unterminated && Set(served).count == served.count && Set(served).isSubset(of: universe)
              && rotating.records.map(\.sequence) == rotating.records.map(\.sequence).sorted(by: >),
          "with new records and rotations during paging, pages stay newest first with nothing twice (\(served.count) records, \(stamped.count) added)")
    try checkPaging(reopened, "after records were written during paging", byTime: false)

    // 旧版本留下的重号：备份 1…21，当前文件 1…3（旧版本轮转后从 1 重编）。同号的记录不分到两页，全部都取得到
    func seeded(_ name: String, _ count: Int, _ prefix: String) throws -> Data {
        let directory = try makeDirectory(name)
        let seed = try AIAuditLog(directory: directory, clock: { tick })
        for index in 1...count { _ = append(seed, "\(prefix)-\(index)") }
        seed.close()
        return try Data(contentsOf: seed.fileURL)
    }
    func legacyLog(_ name: String, backup: Data, live: Data) throws -> AIAuditLog {
        let directory = try makeDirectory(name)
        try backup.write(to: directory.appendingPathComponent(AIAuditLog.rotatedFileName))
        try live.write(to: directory.appendingPathComponent(AIAuditLog.fileName))
        return try AIAuditLog(directory: directory, options: tiny, clock: { tick })
    }
    /// 分页应有的次序：序号大的在前；同号的，写在后面的在前
    func pagedOrder(_ records: [AIAuditRecord]) -> [AIAuditRecord] {
        records.enumerated().sorted { lhs, rhs in
            lhs.element.sequence != rhs.element.sequence ? lhs.element.sequence > rhs.element.sequence : lhs.offset > rhs.offset
        }.map(\.element)
    }
    let backup = try seeded("paging-backup", 21, "backup")
    let legacy = try legacyLog("legacy", backup: backup, live: try seeded("paging-live", 3, "live"))
    defer { legacy.close() }
    let legacyOnDisk = try aiAuditRecords(onDisk: legacy)
    check(legacyOnDisk.map(\.sequence) == Array(1...21) + [1, 2, 3],
          "the legacy fixture holds two records numbered 1 (\(legacyOnDisk.map(\.sequence)))")
    try aiAuditCheckPaging(legacy, "legacy duplicates", expected: pagedOrder(legacyOnDisk), uniqueSequences: false)

    // 验收单里的两个游标：before=2、limit=1 以前只回一条序号 1，再往前就取空，另一条再也取不到
    let both = try legacy.desktopPage(before: 2, limit: 1, export: false)
    check(both["records"].arrayValue?.map { $0["action"] } == [.string("live-1"), .string("backup-1")]
              && both["nextBefore"] == .null,
          "one page carries both records numbered 1, the newer first (\(both))")
    let exported = try legacy.desktopPage(before: 2, limit: 1, export: true)
    check(exported["jsonl"].stringValue?.split(separator: "\n").count == 2 && exported["nextBefore"] == .null,
          "the page exported for the same cursor carries the same two records")
    let pastEnd = try legacy.desktopPage(before: 1, limit: 1, export: false)
    check(pastEnd["records"].arrayValue?.isEmpty == true && pastEnd["nextBefore"] == .null, "before=1 is past the oldest record")

    // 接着往下写：新记录排在最前，旧记录照样全部取得到
    check(append(legacy, "after-legacy") && append(legacy, "after-legacy-2"), "the legacy log accepts new records")
    let afterLegacy = try aiAuditRecords(onDisk: legacy)
    check(afterLegacy.map(\.sequence) == Array(1...21) + [1, 2, 3, 22, 23],
          "new records take the sequences past both files (\(afterLegacy.map(\.sequence)))")
    try aiAuditCheckPaging(legacy, "legacy duplicates with new records", expected: pagedOrder(afterLegacy), uniqueSequences: false)

    // 重号更多：当前文件比备份长；重号只有一处：当前文件只有一条
    let longer = try legacyLog("legacy-longer-live", backup: backup, live: try seeded("paging-longer-live", 25, "live"))
    defer { longer.close() }
    try aiAuditCheckPaging(longer, "legacy duplicates with a longer live file",
                           expected: pagedOrder(try aiAuditRecords(onDisk: longer)), uniqueSequences: false)
    let single = try legacyLog("legacy-single", backup: backup, live: try seeded("paging-single-live", 1, "live"))
    defer { single.close() }
    try aiAuditCheckPaging(single, "legacy duplicates with a single live record",
                           expected: pagedOrder(try aiAuditRecords(onDisk: single)), uniqueSequences: false)
}
