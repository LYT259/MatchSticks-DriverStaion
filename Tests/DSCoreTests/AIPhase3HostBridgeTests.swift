import Foundation
import DSCore
#if DEBUG
@testable import DSCoreFFI
#else
import DSCoreFFI
#endif

func runAIPhase3HostBridgeTests() {
    runTest("aiPhase3Endpoint", phase3Endpoint)
    runTest("aiPhase3Approval", phase3Approval)
    runTest("aiPhase3Host", phase3Host)
    runTest("aiPhase3AuditOwnership", phase3AuditOwnership)
    runTest("aiPhase3AuditReleaseOnStop", phase3AuditReleaseOnStop)
    runTest("aiIssue516AuditTailVsListen", aiIssue516AuditTailVsListen)
    runTest("aiIssue516ListenStartFailureReleasesLock", aiIssue516ListenStartFailureReleasesLock)
    runTest("aiIssue516ListenPreemptedReleasesLock", aiIssue516ListenPreemptedReleasesLock)
    runTest("aiPhase3PendingSafety", phase3PendingSafety)
    runTest("aiPhase3History", phase3History)
    runTest("aiPhase3Boundaries", phase3Boundaries)
    runTest("aiPhase3DisableBarrier", phase3DisableBarrier)
    runTest("aiPhase3Path", phase3Path)
    runTest("aiPhase3CLIHealthDiagnostics", phase3CLIHealthDiagnostics)
    runTest("aiPhase3ApprovalIPC", phase3ApprovalIPC)
    runTest("aiPhase3ApprovalSessionLifecycle", phase3ApprovalSessionLifecycle)
    runTest("aiPhase3Loopback", phase3Loopback)
    runTest("aiPhase3FixtureHeartbeat", phase3FixtureHeartbeat)
    runTest("aiPhase3HaltOrdering", phase3HaltOrdering)
    runTest("aiPhase3SynchronousDisable") {
        // #259 不用替代发送钩子，真实 DSClient 在补帧后才调用 tickHook。
        let client = DSClient()
        let bridge = CoreBridge(client: client)
        let tick = DispatchSemaphore(value: 0)
        client.tickHook = { _, control in if !control.enabled { tick.signal() } }
        for _ in 0..<8 {
            bridge.lifecycleDisable(reason: .systemSleep)
            check(tick.wait(timeout: .now()) == .success, "生命周期调用返回前已有最终失能帧")
        }
    }
}

// #267 让上一份租约的审计占住控制队列。人工停机返回后，宿主可以立即应用新策略。
private func phase3HaltOrdering() {
    let dir = aiTempDirectory("phase3-halt")
    defer { try? FileManager.default.removeItem(at: dir) }
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    do {
        var first = true  // 仅由审计锁内的时钟访问
        let audit = try AIAuditLog(directory: dir) {
            if first {
                first = false
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            return Date()
        }
        defer { audit.close() }
        let policy = AIPolicy.preset(.simOnly)
        let leases = AILeaseGuard(policy: policy, clock: AIManualClock())
        let plane = AIControlPlane(policy: AIPolicyAuthority(policy: policy), leaseGuard: leases, audit: audit)
        let target = AIPolicyTarget.verify(configuredHost: p3Host, resolvedAddresses: [p3Host], peerAddress: p3Host)
        func acquire() throws -> AILeaseGuard.Lease {
            try leases.requestLease(session: "host", mode: .teleop, target: target, duration: 3,
                                    approved: true, safety: .init(commConnected: true)).get()
        }
        let previous = try acquire()
        check(leases.release(leaseID: previous.id, session: "host"), "准备上一份租约的结束事件")
        _ = try acquire()
        DispatchQueue.global().async {
            _ = try? plane.handle("input.clear", session: "host")
        }
        guard entered.wait(timeout: .now() + 3) == .success else {
            release.signal()
            plane.detach()
            check(false, "控制队列未进入前一事件的审计")
            return
        }
        let applied = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            // 旧实现提前返回，收紧策略会抢先摘掉租约。同步实现会等队列恢复。
            _ = applied.wait(timeout: .now() + 0.15)
            release.signal()
        }
        plane.halt(reason: "policy_tightened")
        let revokedAtReturn = leases.activeLease == nil
        leases.applyPolicy(.headlessReadOnly, requiredActions: [.revokeLeases])
        applied.signal()
        plane.detach()
        check(revokedAtReturn, "人工停机返回时已撤销租约")
        let stops = try audit.read().filter { $0.action == "control.disable" }
        check(stops.count == 1 && stops.first?.reason == "policy_tightened", "策略更新不能抢走人工停机审计原因")
    } catch { check(false, "人工停机顺序 \(error)") }
}

private func phase3Approval() {
    let clock = AIManualClock()
    let queue = AIApprovalQueue(clock: clock)
    let request = AIApprovalQueue.Request(session: "one", method: "enable", target: "127.0.0.1",
                                          params: ["duration": 2], leaseID: nil)
    do {
        let unavailable = AIApprovalQueue(clock: clock, random: { _ in nil })
        check((try? unavailable.enqueue(request)) == nil, "随机源不可用时拒绝")
        var huge = request
        huge.params = ["bytes": .string(String(repeating: "a", count: 16_384))]
        check((try? queue.enqueue(huge)) == nil, "单项体积有界")
        let id = try queue.enqueue(request)
        check(queue.pending.count == 1, "入队")
        let token = try queue.approve(id)
        check((try? queue.approve(id)) == nil, "不能二次签发")
        check(queue.consume(token, for: request), "单次消费")
        check(!queue.consume(token, for: request), "禁止重放")
        for field in 0..<5 {
            var forged = request
            switch field {
            case 0: forged.params = ["duration": 3]
            case 1: forged.method = "mode.set"
            case 2: forged.target = "192.0.2.1"
            case 3: forged.session = "two"
            default: forged.leaseID = 4
            }
            let next = try queue.enqueue(request)
            let grant = try queue.approve(next)
            check(!queue.consume(grant, for: forged) && !queue.consume(grant, for: request), "篡改即烧毁 \(field)")
        }
        let expired = try queue.enqueue(request)
        let late = try queue.approve(expired)
        clock.advance(by: AIApprovalQueue.tokenTTL)
        check(!queue.consume(late, for: request), "短令牌到期边界")
        let refused = try queue.enqueue(request)
        try queue.reject(refused)
        check((try? queue.approve(refused)) == nil, "拒绝不可反悔")
        queue.invalidateAll()
        for i in 0..<AIApprovalQueue.capacity {
            var next = request
            next.session = String(i)
            _ = try queue.enqueue(next)
        }
        check((try? queue.enqueue(request)) == nil, "防洪泛")
        clock.advance(by: AIApprovalQueue.pendingTTL)
        check(queue.pending.isEmpty, "到时清空")
        let last = try queue.enqueue(request)
        let signed = try queue.approve(last)
        queue.invalidateAll()
        check(!queue.consume(signed, for: request), "停机作废已签令牌")

        // #314：pending 必须透传精确的 rawRequestJson 与 rawParamsJson，无损保留 64 位大整数与超长字符串，并与 consume 绑定逐字节一致
        let longPayload = String(repeating: "x", count: 1800) + "-TAIL-314"
        let exactReq = AIApprovalQueue.Request(
            session: "big",
            method: "nt.set",
            target: "127.0.0.1",
            params: [
                "bigUnsafe": .int(9_007_199_254_740_993),
                "bigMax": .int(Int64.max),
                "bigMin": .int(Int64.min),
                "payload": .string(longPayload),
            ],
            leaseID: nil
        )
        let exactID = try queue.enqueue(exactReq)
        guard let item = queue.pending.first(where: { $0["id"].stringValue == exactID }) else {
            check(false, "#314 pending 缺少刚入队的精确审批项")
            return
        }
        let rawParams = item["rawParamsJson"].stringValue ?? ""
        let rawRequest = item["rawRequestJson"].stringValue ?? ""
        check(rawParams.contains("9007199254740993"), "#314 rawParamsJson 必须精确保留 2^53+1")
        check(rawParams.contains("9223372036854775807") && rawParams.contains("-9223372036854775808"),
              "#314 rawParamsJson 必须精确保留 Int64 极值")
        check(rawParams.contains("-TAIL-314"), "#314 rawParamsJson 不得截断 1800+ 字符尾部")
        check(rawParams == AIJSON.encodeToString(exactReq.params) && rawRequest == AIJSON.encodeToString(item["request"]), "#314 rawRequestJson/rawParamsJson 必须与后端绑定完全一致")
        let exactToken = try queue.approve(exactID)
        check(queue.consume(exactToken, for: exactReq), "#314 精确请求单次消费通过")
    } catch { check(false, "审批异常 \(error)") }
}

private let p3Host = "127.0.0.1"
private let p3Sim: AIJSON = ["level":"simOnly", "guardrails":["maxStickMagnitude":0.25, "requirePerEnableApproval":false]]
private let p3Ask: AIJSON = ["level":"askBeforeAct", "guardrails":["allowVirtualInput":true, "allowNT4Write":true]]

private func callAI(_ bridge: CoreBridge, _ op: String, _ args: AIJSON = [:]) -> AIJSON {
    let ptr = OpaquePointer(Unmanaged.passUnretained(bridge).toOpaque())
    return withExtendedLifetime(bridge) {
        guard let raw = ds_core_ai_call(ptr, operation: op, argumentsJSON: args.description) else { return .null }
        defer { ds_core_free_string(raw) }
        return (try? AIJSON.decode(String(cString: raw))) ?? .null
    }
}
private func p3Ready(_ bridge: CoreBridge) {
    bridge.setGlobalStopState(.ready)
    bridge.setLifecycleMonitor(.active)
    bridge.heartbeat()
}
private func phase3Host() {
    let b = CoreBridge()
    b.setProbeSession(true)
    _ = b.configure(team: 0, manualIP: p3Host, protocolKind: 0)
    b.handleClientEvent(.commState(.connected(host: p3Host)))
    check(callAI(b, "snapshot")["data"]["policy"]["level"] == "off", "启动关闭")
    check(callAI(b, "policy_update", p3Sim)["ok"] == false, "AI 不接受探针豁免")
    p3Ready(b)
    for policy: AIJSON in [["level":"fullAccess"], ["level":"benchTuning"], ["level":"simOnly","guardrails":["allowRealRobot":true]],
                           ["level":"simOnly","guardrails":["allowRebootRoboRIO":true]], ["level":"simOnly","approved":true]] {
        check(callAI(b, "policy_update", policy)["ok"] == false, "阶段上限与未知字段拒绝")
    }
    _ = b.pushJoysticks(json: #"[{"axes":[1],"buttons":0,"buttonCount":0}]"#)
    check(callAI(b, "policy_update", p3Sim)["ok"] == false, "有实体操作时禁止放宽")
    _ = b.pushJoysticks(json: "[]")
    check(callAI(b, "policy_update", p3Sim)["ok"] == true, "空闲时放宽")
    b.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(b.currentSnapshot.control.enabled, "模拟人工运行")
    check(callAI(b,"policy_update",["level":"simOnly"])["ok"] == false && b.currentSnapshot.control.enabled, "运行期放宽拒绝")
    check(callAI(b,"policy_update",["level":"readOnly"])["ok"] == true && !b.currentSnapshot.control.enabled, "运行期收紧同步停机")
    b.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(callAI(b, "pause")["ok"] == true && !b.currentSnapshot.control.enabled, "随时暂停")
    check(callAI(b,"snapshot")["data"]["paused"] == true, "暂停保持")
    b.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(callAI(b,"cutoff")["ok"] == true && !b.currentSnapshot.control.enabled, "随时切断")
    check(callAI(b,"snapshot")["data"]["policy"]["level"] == "off", "切断回到关闭")
    for op in ["enable","policy_set","estop_reset","input.set"] {
        check(callAI(b,op)["ok"] == false, "宿主无控制旁路 \(op)")
    }
    b.triggerEstop()
    _ = callAI(b,"cutoff")
    check(b.currentSnapshot.control.estop, "切断不解锁")
}

private func phase3AuditOwnership() {
    #if os(Windows)
    let root = aiTempDirectory("phase3-audit-owner")
    let firstEndpoint = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Audit-A-\(UUID().uuidString)")
    let secondEndpoint = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Audit-B-\(UUID().uuidString)")
    #else
    guard let root = aiShortTempDirectory("p3audit") else { check(false, "没有临时目录"); return }
    let firstEndpoint = AILocalEndpoint(address: root.path + "/first.sock")
    let secondEndpoint = AILocalEndpoint(address: root.path + "/second.sock")
    #endif
    defer { try? FileManager.default.removeItem(at: root) }
    let firstConfiguration = AIDesktopConfiguration(endpoint: firstEndpoint, tokenFile: root.appendingPathComponent("first.token").path,
                                                     auditDirectory: root)
    let secondConfiguration = AIDesktopConfiguration(endpoint: secondEndpoint, tokenFile: root.appendingPathComponent("second.token").path,
                                                      auditDirectory: root)
    var first: CoreBridge? = CoreBridge(client: DSClient(), ai: firstConfiguration)
    let second = CoreBridge(client: DSClient(), ai: secondConfiguration)
    defer { second.stop() }
    p3Ready(first!)
    p3Ready(second)
    check(callAI(first!, "policy_update", p3Sim)["ok"] == true, "第一个宿主的仿真策略就绪")
    check(callAI(second, "policy_update", p3Sim)["ok"] == true, "第二个宿主的仿真策略就绪")
    check(callAI(first!, "listen")["ok"] == true, "第一个宿主取得审计所有权并启动监听")

    let readOnlyPage = callAI(second, "audit_page", ["limit": 100])
    check(readOnlyPage["ok"] == true && readOnlyPage["data"]["records"].arrayValue?.isEmpty == false,
          "第二个宿主在第一个写入者运行时读取一致的分页快照")
    let deniedListen = callAI(second, "listen")
    check(deniedListen["ok"] == false && deniedListen["error"]["code"] == "UNAVAILABLE",
          "第二个宿主取得只读日志后仍不能启动 AI 控制监听")
    check(callAI(second, "snapshot")["data"]["listening"] == false
          && callAI(second, "cli_health")["data"]["listening"] == false,
          "拒绝审计写入的宿主没有监听或凭据就绪假象")

    second.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    second.triggerDisable()
    check(!second.currentSnapshot.control.enabled, "只读审计不挡住人工失能")
    second.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    second.triggerEstop()
    check(!second.currentSnapshot.control.enabled && second.currentSnapshot.control.estop,
          "只读审计不挡住人工急停与锁存")
    let cutOff = callAI(second, "cutoff")
    check(cutOff["ok"] == false && callAI(second, "snapshot")["data"]["policy"]["level"] == "off"
          && !second.currentSnapshot.control.enabled && second.currentSnapshot.control.estop,
          "切断在审计拒写时仍先完成撤权和停机，且不复位急停")

    first?.stop()
    first = nil
    let ownershipProbe = try? AIAuditLog(directory: root)
    check(ownershipProbe?.isReadOnly == false, "第一个桥接宿主释放后目录写所有权可由新实例取得")
    ownershipProbe?.close()
    second.clearEstop()
    let policyAfterRecovery = callAI(second, "policy_update", p3Sim)
    let recovered = callAI(second, "listen")
    check(recovered["ok"] == true && callAI(second, "snapshot")["data"]["listening"] == true,
          "原写入者退出后，已有只读宿主重新竞争所有权并可显式启动监听（policy=\(policyAfterRecovery), listen=\(recovered), snapshot=\(callAI(second, "snapshot"))）")
    check(callAI(second, "audit_export")["data"]["jsonl"].stringValue?.contains("desktop.start") == true,
          "恢复后的宿主把新监听事件追加到原审计流")
    check(callAI(second, "cutoff")["ok"] == true, "恢复后的宿主仍能正常切断")

    #if os(Windows)
    let thirdEndpoint = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Audit-C-\(UUID().uuidString)")
    #else
    let thirdEndpoint = AILocalEndpoint(address: root.path + "/third.sock")
    #endif
    let thirdConfiguration = AIDesktopConfiguration(endpoint: thirdEndpoint, tokenFile: root.appendingPathComponent("third.token").path,
                                                     auditDirectory: root)
    let third = CoreBridge(client: DSClient(), ai: thirdConfiguration)
    defer { third.stop() }
    p3Ready(third)
    check(callAI(third, "policy_update", p3Sim)["ok"] == true, "后继宿主的仿真策略就绪")
    let afterCutoff = callAI(third, "listen")
    check(afterCutoff["ok"] == true && callAI(third, "snapshot")["data"]["listening"] == true,
          "切断释放审计写所有权，原宿主仍存活也不挡住后继宿主监听（\(afterCutoff)）")
    check(callAI(third, "cutoff")["ok"] == true, "后继宿主正常切断")
}

// MARK: #471 CoreBridge 在切断 / 切回 Off / 停机 / 审计失败 / 析构时同步释放审计写锁

private func phase3AuditReleaseOnStop() {
    let fm = FileManager.default
    let base: URL
    #if os(Windows)
    base = aiTempDirectory("p3-audit-release")
    #else
    guard let shortBase = aiShortTempDirectory("p471") else { check(false, "没有临时目录"); return }
    base = shortBase
    #endif
    defer { try? fm.removeItem(at: base) }

    func makeEndpoint(_ tag: String) -> AILocalEndpoint {
        #if os(Windows)
        return AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-471-\(tag)-\(UUID().uuidString)")
        #else
        return AILocalEndpoint(address: base.path + "/\(tag)-\(UUID().uuidString.prefix(8)).sock")
        #endif
    }

    func makeBridge(_ tag: String, in dir: URL) -> CoreBridge {
        let config = AIDesktopConfiguration(endpoint: makeEndpoint(tag),
                                            tokenFile: dir.appendingPathComponent("\(tag).token").path,
                                            auditDirectory: dir)
        let bridge = CoreBridge(client: DSClient(), ai: config)
        p3Ready(bridge)
        return bridge
    }

    func startWriter(_ bridge: CoreBridge, label: String) -> Bool {
        let policy = callAI(bridge, "policy_update", p3Sim)
        let listen = callAI(bridge, "listen")
        let ok = policy["ok"] == true && listen["ok"] == true
            && callAI(bridge, "snapshot")["data"]["listening"].boolValue == true
        check(ok, "#471 \(label): 起始监听与审计写所有权就绪（policy=\(policy), listen=\(listen)）")
        return ok
    }

    /// 同步检查目录排他文件锁当前是否空闲，且后继宿主能立即以写所有权监听（不落只读、不报 UNAVAILABLE）。
    func assertWriteOwnershipReleased(in dir: URL, label: String, auditActionExpected: String? = nil) {
        var rawWritable = false
        var rawHealthy = false
        do {
            let probe = try AIAuditLog(directory: dir)
            rawWritable = !probe.isReadOnly
            rawHealthy = probe.isWriteHealthy
            probe.close()
        } catch {
            check(false, "#471 \(label): 打开 AIAuditLog 探测抛错 \(error)")
        }
        check(rawWritable && rawHealthy,
              "#471 \(label): 写锁已同步释放（isReadOnly 应为 false，实际 writable=\(rawWritable), healthy=\(rawHealthy)）")
        if let expected = auditActionExpected {
            if let reader = try? AIAuditLog(directory: dir) {
                let all = (try? reader.read(AIAuditLog.Query(newestFirst: false))) ?? []
                reader.close()
                check(all.contains { $0.action == expected },
                      "#471 \(label): 关闭前已落盘审计 \(expected)（实际 \(all.map(\.action))）")
            } else {
                check(false, "#471 \(label): 读取审计日志核对 \(expected) 失败")
            }
        }

        let next = makeBridge("next", in: dir)
        defer { next.stop() }
        _ = callAI(next, "policy_update", p3Sim)
        let listen = callAI(next, "listen")
        check(listen["ok"].boolValue == true && callAI(next, "snapshot")["data"]["listening"].boolValue == true,
              "#471 \(label): 后继宿主立即取得写所有权并监听成功（listen=\(listen)）")
        _ = callAI(next, "cutoff")
    }

    func makeSubdir(_ name: String) -> URL? {
        let dir = base.appendingPathComponent(name, isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return dir
        } catch {
            check(false, "#471 \(name): 建子目录失败 \(error)")
            return nil
        }
    }

    // 1. cutoff：原对象仍存活，且显式保留旧 AIDesktopServer（它强引用 audit 日志）也不占写锁。
    if let dir = makeSubdir("cutoff") {
        let first = makeBridge("first", in: dir)
        defer { first.stop() }
        if startWriter(first, label: "cutoff") {
            #if DEBUG
            let retainedServer = first.aiServer
            #endif
            let result = callAI(first, "cutoff")
            check(result["ok"] == true, "#471 cutoff: cutoff 命令成功（\(result)）")
            check(callAI(first, "snapshot")["ok"] == true, "#471 cutoff: 原 CoreBridge 对象仍存活可用")
            assertWriteOwnershipReleased(in: dir, label: "cutoff", auditActionExpected: "desktop.cutoff")
            #if DEBUG
            _ = retainedServer
            #endif
        }
    }

    // 2. policy_update 切回 off：原对象仍存活，写所有权立即交还。
    if let dir = makeSubdir("policy-off") {
        let first = makeBridge("first", in: dir)
        defer { first.stop() }
        if startWriter(first, label: "policy-off") {
            #if DEBUG
            let retainedServer = first.aiServer
            #endif
            let result = callAI(first, "policy_update", ["level": "off"])
            check(result["ok"] == true, "#471 policy-off: policy_update(off) 成功（\(result)）")
            assertWriteOwnershipReleased(in: dir, label: "policy-off", auditActionExpected: "desktop.policy_update")
            #if DEBUG
            _ = retainedServer
            #endif
        }
    }

    // 3. CoreBridge.stop()：不析构原对象、监听未先切 Off 时直接停机。
    if let dir = makeSubdir("stop") {
        let first = makeBridge("first", in: dir)
        if startWriter(first, label: "stop") {
            #if DEBUG
            let retainedServer = first.aiServer
            #endif
            first.stop()
            check(callAI(first, "snapshot")["ok"] == true, "#471 stop: 停机后原 CoreBridge 对象仍存活")
            assertWriteOwnershipReleased(in: dir, label: "stop")
            #if DEBUG
            _ = retainedServer
            #endif
        }
    }

    // 3b. lifecycleDisable(.windowClosed)（不经 stop() 的生命周期关窗路径）同样释放写锁。
    if let dir = makeSubdir("window-closed") {
        let first = makeBridge("first", in: dir)
        defer { first.stop() }
        if startWriter(first, label: "windowClosed") {
            first.lifecycleDisable(reason: .windowClosed)
            assertWriteOwnershipReleased(in: dir, label: "windowClosed")
        }
    }

    // 4. aiFailed(_:)：当前监听实例报告审计失败，原对象仍存活。
    #if DEBUG
    if let dir = makeSubdir("ai-failed") {
        let first = makeBridge("first", in: dir)
        defer { first.stop() }
        if startWriter(first, label: "aiFailed"), let server = first.aiServer {
            first.aiFailed(server)
            check(callAI(first, "snapshot")["ok"] == true
                  && callAI(first, "snapshot")["data"]["listening"].boolValue == false,
                  "#471 aiFailed: 审计失败后监听关闭且原对象仍存活")
            assertWriteOwnershipReleased(in: dir, label: "aiFailed")
            _ = server
        }
    }

    // 5. deinit：原桥接对象释放时，即使旧 AIDesktopServer（及其 audit 引用）仍在外部存活，写锁也同步释放。
    if let dir = makeSubdir("deinit") {
        var dying: CoreBridge? = makeBridge("dying", in: dir)
        weak let weakDying = dying
        var retainedServer: AIDesktopServer?
        if let bridge = dying, startWriter(bridge, label: "deinit") {
            retainedServer = bridge.aiServer
        }
        dying = nil
        check(dying == nil && weakDying == nil, "#471 deinit: 桥接对象已真正释放")
        assertWriteOwnershipReleased(in: dir, label: "deinit")
        _ = retainedServer
    }
    #endif
}

private struct Phase3Files: AICLIFileSystem {
    let binary: Bool
    let shadowed: Bool
    func available(_ executable: URL) -> Bool { binary }
    func occupied(_ url: URL) -> Bool { shadowed }
    func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool { action != .uninstall }
}

private struct Phase3ThrowingFiles: AICLIFileSystem {
    let binary: Bool
    let shadowed: Bool
    let reason: String
    func available(_ executable: URL) -> Bool { binary }
    func occupied(_ url: URL) -> Bool { shadowed }
    func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool {
        throw AIDenial(code: .deniedByPolicy, reason: reason)
    }
}

private func phase3CLIHealthDiagnostics() {
    #if os(Windows)
    let product = "MatchSticksDriverStaionCLI.exe"
    let linkName = "msds-ai-cli.exe"
    let separator = ";"
    #else
    let product = "MatchSticksDriverStaionCLI"
    let linkName = "msds-ai-cli"
    let separator = ":"
    #endif
    let fm = FileManager.default

    func withLiveBridge(cli: AICLIPath, body: (CoreBridge, AIIPCClient, URL) throws -> Void) {
        #if os(Windows)
        let dir = aiTempDirectory("phase3-health")
        let socket = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Health-\(UUID().uuidString)")
        #else
        guard let dir = aiShortTempDirectory("p3hlth") else { check(false, "没有临时目录"); return }
        let socket = AILocalEndpoint(address: dir.path + "/ai-cli.sock")
        #endif
        defer { try? fm.removeItem(at: dir) }
        let robot = AISimRobot()
        do {
            try robot.start()
            defer { robot.stop() }
            guard let endpoint = robot.endpoint else { check(false, "无仿真端点"); return }
            let client = DSClient()
            client.updateConfig { c in
                c.controlPort = endpoint.controlPort
                c.responsePort = 0
                c.tcpPort = 0
            }
            let token = dir.appendingPathComponent("ai-cli.token").path
            let config = AIDesktopConfiguration(endpoint: socket, tokenFile: token, auditDirectory: dir,
                                                ntPort: endpoint.ntPort, cli: cli)
            let bridge = CoreBridge(client: client, ai: config)
            p3Ready(bridge)
            _ = bridge.configure(team: 0, manualIP: p3Host, protocolKind: 0)
            bridge.start()
            defer { bridge.stop() }
            guard p3Wait(bridge, { (try? AIJSON.decode(bridge.pollJSON()))?["robot"]["hasRobotCode"] == true }) else {
                check(false, "本机仿真未就绪"); return
            }
            check(callAI(bridge, "policy_update", ["level": "readOnly"])["ok"] == true, "开启只读策略")
            check(callAI(bridge, "listen")["ok"] == true, "启动本机监听")
            var ipcConfig = AIIPCClient.Options()
            ipcConfig.tokenFilePath = token
            let ipc = AIIPCClient(endpoint: socket, options: ipcConfig)
            try ipc.connect()
            defer { ipc.close() }
            check(p3Wait(bridge) { callAI(bridge, "snapshot")["data"]["sessions"].arrayValue?.count == 1 }, "测试会话已认证")
            try body(bridge, ipc, dir)
        } catch {
            check(false, "CLI 健康夹具 \(error)")
        }
    }

    // 1. 自定义抛错文件系统与非法 CLI 配置：cli_health 必须降级返回结构化诊断且保留监听/凭据/会话字段，install/uninstall 仍严格拒绝。
    do {
        let root = fm.temporaryDirectory
        let binary = root.appendingPathComponent(product)
        let bin = root.appendingPathComponent(".local/bin")
        let throwingCLI = AICLIPath(home: root, executable: binary, searchPath: bin.path,
                                    fileSystem: Phase3ThrowingFiles(binary: true, shadowed: false, reason: "unsafe_cli_path"))
        withLiveBridge(cli: throwingCLI) { bridge, _, _ in
            let res = callAI(bridge, "cli_health")
            check(res["ok"] == true, "抛错文件系统下 cli_health 不整包报错")
            let data = res["data"]
            check(data["installed"] == false && data["healthy"] == false
                  && data["binaryAvailable"] == true && data["onPath"] == true && data["shadowed"] == false
                  && data["pathIssue"] == "unsafe_cli_path"
                  && data["listening"] == true && data["tokenReady"] == true && data["authenticatedSessions"] == 1,
                  "抛错文件系统下 cli_health 保留独立监听、凭据、会话与路径诊断")
            let ins = callAI(bridge, "cli_install")
            check(ins["ok"] == false && ins["error"]["code"] == "DENIED_BY_POLICY" && ins["error"]["reason"] == "unsafe_cli_path",
                  "抛错文件系统下 cli_install 仍严格拒绝")
            let unins = callAI(bridge, "cli_uninstall")
            check(unins["ok"] == false && unins["error"]["code"] == "DENIED_BY_POLICY" && unins["error"]["reason"] == "unsafe_cli_path",
                  "抛错文件系统下 cli_uninstall 仍严格拒绝")
        }

        let badExecCLI = AICLIPath(home: root, executable: root.appendingPathComponent("unexpected"), searchPath: bin.path)
        withLiveBridge(cli: badExecCLI) { bridge, _, _ in
            let res = callAI(bridge, "cli_health")
            check(res["ok"] == true, "非法程序名配置下 cli_health 不整包报错")
            let data = res["data"]
            check(data["installed"] == false && data["binaryAvailable"] == false && data["healthy"] == false
                  && data["pathIssue"] == "unsafe_cli_path"
                  && data["listening"] == true && data["tokenReady"] == true && data["authenticatedSessions"] == 1,
                  "非法程序名配置下 cli_health 仍返回监听、凭据与认证会话数")
            let ins = callAI(bridge, "cli_install")
            check(ins["ok"] == false && ins["error"]["reason"] == "unsafe_cli_path", "非法程序名下 cli_install 仍拒绝")
            let unins = callAI(bridge, "cli_uninstall")
            check(unins["ok"] == false && unins["error"]["reason"] == "unsafe_cli_path", "非法程序名下 cli_uninstall 仍拒绝")
        }
    }

    // 2. 真实隔离文件系统：普通文件占用、过期/外来符号链接、不安全目录权限（0775/0777）、目录链接、正常安装/卸载与并发健康检查。
    let fixture = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ai-health-\(UUID().uuidString)")
    let home = fixture.appendingPathComponent("home")
    let appDir = fixture.appendingPathComponent("app")
    let cliExec = appDir.appendingPathComponent(product)
    let localDir = home.appendingPathComponent(".local")
    let binDir = localDir.appendingPathComponent("bin")
    let entry = binDir.appendingPathComponent(linkName)
    let shadowDir = fixture.appendingPathComponent("shadow")
    let outside = fixture.appendingPathComponent("outside")
    do {
        #if os(Windows)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: false)
        try fm.createDirectory(at: shadowDir, withIntermediateDirectories: false)
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("cli".utf8).write(to: cliExec)
        #else
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: appDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: shadowDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: outside, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("cli".utf8).write(to: cliExec)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cliExec.path)
        #endif
        defer { try? fm.removeItem(at: fixture) }

        let cli = AICLIPath(home: home, executable: cliExec, searchPath: binDir.path)
        withLiveBridge(cli: cli) { bridge, _, runDir in
            // 2a. 干净未安装状态
            let clean = callAI(bridge, "cli_health")
            check(clean["ok"] == true && clean["data"]["installed"] == false && clean["data"]["binaryAvailable"] == true
                  && clean["data"]["onPath"] == true && clean["data"]["shadowed"] == false
                  && clean["data"]["healthy"] == false && clean["data"]["pathIssue"].isNull
                  && clean["data"]["listening"] == true && clean["data"]["tokenReady"] == true
                  && clean["data"]["authenticatedSessions"] == 1,
                  "干净未安装态 cli_health 返回完整结构化字段且无路径异常")

            // 2b. 同名普通文件占用：health 不抛错且保留监听/凭据/会话，install/uninstall 拒绝且不改动用户文件
            #if os(Windows)
            try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
            #else
            try fm.createDirectory(at: localDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: binDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            #endif
            let userContent = Data("user-owned-cli-binary".utf8)
            try userContent.write(to: entry)
            let regHealth = callAI(bridge, "cli_health")
            check(regHealth["ok"] == true, "同名普通文件下 cli_health 不整包报错")
            check(regHealth["data"]["installed"] == false && regHealth["data"]["healthy"] == false
                  && regHealth["data"]["binaryAvailable"] == true && regHealth["data"]["onPath"] == true
                  && regHealth["data"]["shadowed"] == false && regHealth["data"]["pathIssue"] == "occupied_by_file"
                  && regHealth["data"]["listening"] == true && regHealth["data"]["tokenReady"] == true
                  && regHealth["data"]["authenticatedSessions"] == 1,
                  "同名普通文件下 cli_health 返回 occupied_by_file 与完整监听诊断")
            let regInstall = callAI(bridge, "cli_install")
            let regUninstall = callAI(bridge, "cli_uninstall")
            check(regInstall["ok"] == false && regInstall["error"]["code"] == "DENIED_BY_POLICY"
                  && regInstall["error"]["reason"] == "unsafe_cli_path",
                  "同名普通文件下 cli_install 严格拒绝")
            check(regUninstall["ok"] == false && regUninstall["error"]["code"] == "DENIED_BY_POLICY"
                  && regUninstall["error"]["reason"] == "unsafe_cli_path",
                  "同名普通文件下 cli_uninstall 严格拒绝")
            check((try? Data(contentsOf: entry)) == userContent && !AISafePath.isSymbolicLink(entry),
                  "同名普通文件内容与类型保持原状未被覆写或删除")
            try fm.removeItem(at: entry)

            // 2c. 指向旧应用路径的过期/悬空符号链接与指向外部文件的符号链接
            let staleTarget = fixture.appendingPathComponent("old-app/\(product)").path
            let symlinkAllowed = (try? fm.createSymbolicLink(atPath: entry.path, withDestinationPath: staleTarget)) != nil
            if symlinkAllowed {
                let staleRecordedTarget = try? fm.destinationOfSymbolicLink(atPath: entry.path)
                let staleHealth = callAI(bridge, "cli_health")
                check(staleHealth["ok"] == true, "过期悬空符号链接下 cli_health 不整包报错")
                check(staleHealth["data"]["installed"] == false && staleHealth["data"]["healthy"] == false
                      && staleHealth["data"]["binaryAvailable"] == true && staleHealth["data"]["onPath"] == true
                      && staleHealth["data"]["shadowed"] == false && staleHealth["data"]["pathIssue"] == "stale_or_foreign_symlink"
                      && staleHealth["data"]["listening"] == true && staleHealth["data"]["tokenReady"] == true
                      && staleHealth["data"]["authenticatedSessions"] == 1,
                      "过期悬空符号链接下 cli_health 返回 stale_or_foreign_symlink 与完整监听诊断")
                let staleInstall = callAI(bridge, "cli_install")
                let staleUninstall = callAI(bridge, "cli_uninstall")
                check(staleInstall["ok"] == false && staleInstall["error"]["reason"] == "unsafe_cli_path",
                      "过期符号链接下 cli_install 严格拒绝")
                check(staleUninstall["ok"] == false && staleUninstall["error"]["reason"] == "unsafe_cli_path",
                      "过期符号链接下 cli_uninstall 严格拒绝")
                check(staleRecordedTarget != nil && (try? fm.destinationOfSymbolicLink(atPath: entry.path)) == staleRecordedTarget,
                      "过期符号链接原样保留")
                try fm.removeItem(at: entry)

                let foreignTarget = outside.appendingPathComponent("other-tool")
                try Data("other".utf8).write(to: foreignTarget)
                try fm.createSymbolicLink(atPath: entry.path, withDestinationPath: foreignTarget.path)
                let foreignRecordedTarget = try? fm.destinationOfSymbolicLink(atPath: entry.path)
                let foreignHealth = callAI(bridge, "cli_health")
                check(foreignHealth["ok"] == true && foreignHealth["data"]["installed"] == false
                      && foreignHealth["data"]["healthy"] == false
                      && foreignHealth["data"]["pathIssue"] == "stale_or_foreign_symlink"
                      && foreignHealth["data"]["listening"] == true && foreignHealth["data"]["tokenReady"] == true
                      && foreignHealth["data"]["authenticatedSessions"] == 1,
                      "外来有效符号链接下 cli_health 降级返回诊断且不报错")
                check(callAI(bridge, "cli_install")["ok"] == false && callAI(bridge, "cli_uninstall")["ok"] == false,
                      "外来符号链接下安装与卸载均严格拒绝")
                check(foreignRecordedTarget != nil && (try? fm.destinationOfSymbolicLink(atPath: entry.path)) == foreignRecordedTarget,
                      "外来符号链接原样保留")
                try fm.removeItem(at: entry)
            }

            #if !os(Windows)
            // 2d. 权限不安全的目录：0775（umask 0002 默认）与 0777，覆盖 .local/bin、.local 与 home 三级目录
            // 即使目录内存在指向正确目标的链接，目录不安全时仍不得报告 installed/healthy。
            try fm.createSymbolicLink(atPath: entry.path, withDestinationPath: cliExec.path)
            for (label, targetDir, mode) in [
                ("0775 .local/bin", binDir, 0o775),
                ("0777 .local/bin", binDir, 0o777),
                ("0775 .local", localDir, 0o775),
                ("0775 home", home, 0o775),
            ] {
                try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: targetDir.path)
                let permHealth = callAI(bridge, "cli_health")
                check(permHealth["ok"] == true, "\(label) 下 cli_health 不整包报错")
                check(permHealth["data"]["installed"] == false && permHealth["data"]["healthy"] == false
                      && permHealth["data"]["binaryAvailable"] == true && permHealth["data"]["onPath"] == true
                      && permHealth["data"]["shadowed"] == false
                      && permHealth["data"]["pathIssue"] == "insecure_directory_permissions"
                      && permHealth["data"]["listening"] == true && permHealth["data"]["tokenReady"] == true
                      && permHealth["data"]["authenticatedSessions"] == 1,
                      "\(label) 下 cli_health 返回 insecure_directory_permissions 与完整监听诊断")
                check(callAI(bridge, "cli_install")["ok"] == false && callAI(bridge, "cli_uninstall")["ok"] == false,
                      "\(label) 下安装与卸载仍严格拒绝")
                check((try? fm.destinationOfSymbolicLink(atPath: entry.path)) == cliExec.path,
                      "\(label) 下拒绝操作不破坏原链接")
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: targetDir.path)
            }
            try fm.removeItem(at: entry)

            // 2e. 符号链接目录（.local/bin 与 .local）与遮蔽检测独立性
            try fm.removeItem(at: binDir)
            try fm.createSymbolicLink(at: binDir, withDestinationURL: outside)
            let symBinHealth = callAI(bridge, "cli_health")
            check(symBinHealth["ok"] == true && symBinHealth["data"]["installed"] == false
                  && symBinHealth["data"]["healthy"] == false
                  && symBinHealth["data"]["pathIssue"] == "unsafe_directory"
                  && symBinHealth["data"]["listening"] == true && symBinHealth["data"]["tokenReady"] == true
                  && symBinHealth["data"]["authenticatedSessions"] == 1,
                  "符号链接 .local/bin 下 cli_health 返回 unsafe_directory 与完整监听诊断")
            check(callAI(bridge, "cli_install")["ok"] == false && callAI(bridge, "cli_uninstall")["ok"] == false,
                  "符号链接 .local/bin 下安装与卸载严格拒绝")
            try fm.removeItem(at: binDir)

            try fm.removeItem(at: localDir)
            try fm.createSymbolicLink(at: localDir, withDestinationURL: outside)
            let symLocalHealth = callAI(bridge, "cli_health")
            check(symLocalHealth["ok"] == true && symLocalHealth["data"]["installed"] == false
                  && symLocalHealth["data"]["healthy"] == false
                  && symLocalHealth["data"]["pathIssue"] == "unsafe_directory"
                  && symLocalHealth["data"]["listening"] == true && symLocalHealth["data"]["tokenReady"] == true
                  && symLocalHealth["data"]["authenticatedSessions"] == 1,
                  "符号链接 .local 下 cli_health 返回 unsafe_directory 与完整监听诊断")
            check(callAI(bridge, "cli_install")["ok"] == false && !fm.fileExists(atPath: outside.appendingPathComponent("bin").path),
                  "符号链接 .local 下安装拒绝且不穿透创建目录")
            try fm.removeItem(at: localDir)

            // 验证 shadow 与 onPath 独立计算：即使 .local 权限不安全，前序 PATH 遮蔽仍准确上报 shadowed: true
            try fm.createDirectory(at: localDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o775])
            try Data("shadow".utf8).write(to: shadowDir.appendingPathComponent(linkName))
            let shadowedPath = AICLIPath(home: home, executable: cliExec, searchPath: shadowDir.path + separator + binDir.path)
            let shadowedReport = try shadowedPath.perform(.health)
            check(shadowedReport["installed"] == false && shadowedReport["binaryAvailable"] == true
                  && shadowedReport["onPath"] == true && shadowedReport["shadowed"] == true
                  && shadowedReport["healthy"] == false
                  && shadowedReport["pathIssue"] == "insecure_directory_permissions",
                  "不安全目录下 binaryAvailable、onPath、shadowed 仍各自独立准确返回")
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: localDir.path)

            // 2f. 正常安装、健康、凭据损坏独立性、并发只读检查、正常卸载与停机后诊断
            let installed = callAI(bridge, "cli_install")
            check(installed["ok"] == true && installed["data"]["installed"] == true
                  && installed["data"]["binaryAvailable"] == true && installed["data"]["onPath"] == true
                  && installed["data"]["shadowed"] == false && installed["data"]["healthy"] == true
                  && installed["data"]["pathIssue"].isNull && installed["data"]["listening"] == true
                  && installed["data"]["tokenReady"] == true && installed["data"]["authenticatedSessions"] == 1,
                  "正常安装返回完全健康且 pathIssue 为 null")

            // 并发调用 cli_health：无数据竞争、全部 ok 且字段一致
            let group = DispatchGroup()
            let failuresLock = NSLock()
            var concurrentFailures = 0
            for _ in 0..<8 {
                group.enter()
                DispatchQueue.global().async {
                    for _ in 0..<8 {
                        let r = callAI(bridge, "cli_health")
                        if r["ok"] != true || r["data"]["installed"] != true || r["data"]["healthy"] != true
                            || r["data"]["listening"] != true || r["data"]["authenticatedSessions"] != 1 {
                            failuresLock.lock()
                            concurrentFailures += 1
                            failuresLock.unlock()
                        }
                    }
                    group.leave()
                }
            }
            check(group.wait(timeout: .now() + 5) == .success && concurrentFailures == 0,
                  "并发 64 次 cli_health 全部返回一致健康诊断")

            // 篡改凭据文件时 tokenReady 独立变 false，但 CLI PATH 健康字段不受影响
            let tokenURL = runDir.appendingPathComponent("ai-cli.token")
            let originalToken = try Data(contentsOf: tokenURL)
            try Data(repeating: 0x00, count: originalToken.count).write(to: tokenURL)
            let badTokenHealth = callAI(bridge, "cli_health")
            check(badTokenHealth["ok"] == true && badTokenHealth["data"]["healthy"] == true
                  && badTokenHealth["data"]["listening"] == true && badTokenHealth["data"]["tokenReady"] == false
                  && badTokenHealth["data"]["authenticatedSessions"] == 1,
                  "凭据文件不一致时 tokenReady 独立上报 false 而路径诊断仍准确")
            try originalToken.write(to: tokenURL)

            let uninstalled = callAI(bridge, "cli_uninstall")
            check(uninstalled["ok"] == true && uninstalled["data"]["installed"] == false
                  && uninstalled["data"]["healthy"] == false && uninstalled["data"]["pathIssue"].isNull,
                  "正常卸载后返回未安装且无路径异常")

            // 切断监听后，过期链接场景依然独立返回 listening=false、tokenReady=false、authenticatedSessions=0
            try fm.createSymbolicLink(atPath: entry.path, withDestinationPath: staleTarget)
            check(callAI(bridge, "cutoff")["ok"] == true, "切断监听")
            let offlineStale = callAI(bridge, "cli_health")
            check(offlineStale["ok"] == true && offlineStale["data"]["installed"] == false
                  && offlineStale["data"]["healthy"] == false
                  && offlineStale["data"]["pathIssue"] == "stale_or_foreign_symlink"
                  && offlineStale["data"]["listening"] == false && offlineStale["data"]["tokenReady"] == false
                  && offlineStale["data"]["authenticatedSessions"] == 0,
                  "未监听且存在过期链接时两组诊断依然各自准确")
            #else
            // Windows 上若允许符号链接，验证正常安装 → 健康 → 卸载完整闭环（含 Windows 反斜杠目标归一化）
            if symlinkAllowed {
                let winInstalled = callAI(bridge, "cli_install")
                check(winInstalled["ok"] == true && winInstalled["data"]["installed"] == true
                      && winInstalled["data"]["healthy"] == true && winInstalled["data"]["pathIssue"].isNull
                      && winInstalled["data"]["listening"] == true && winInstalled["data"]["tokenReady"] == true
                      && winInstalled["data"]["authenticatedSessions"] == 1,
                      "Windows 正常安装返回健康且 pathIssue 为 null")
                let winHealth = callAI(bridge, "cli_health")
                check(winHealth["ok"] == true && winHealth["data"]["installed"] == true
                      && winHealth["data"]["healthy"] == true && winHealth["data"]["pathIssue"].isNull,
                      "Windows 安装后 cli_health 识别自有符号链接并报告健康")
                let winUninstalled = callAI(bridge, "cli_uninstall")
                check(winUninstalled["ok"] == true && winUninstalled["data"]["installed"] == false
                      && winUninstalled["data"]["healthy"] == false && winUninstalled["data"]["pathIssue"].isNull,
                      "Windows 正常卸载自有符号链接")
            }
            // Windows 上同样验证非目录 .local 占用时 cli_health 不抛错且安装卸载拒绝
            try fm.removeItem(at: binDir)
            try fm.removeItem(at: localDir)
            try Data("file".utf8).write(to: localDir)
            let fileLocalHealth = callAI(bridge, "cli_health")
            check(fileLocalHealth["ok"] == true && fileLocalHealth["data"]["installed"] == false
                  && fileLocalHealth["data"]["healthy"] == false
                  && fileLocalHealth["data"]["pathIssue"] == "unsafe_directory"
                  && fileLocalHealth["data"]["listening"] == true && fileLocalHealth["data"]["tokenReady"] == true
                  && fileLocalHealth["data"]["authenticatedSessions"] == 1,
                  "非目录 .local 占用时 cli_health 返回 unsafe_directory 与完整监听诊断")
            check(callAI(bridge, "cli_install")["ok"] == false && callAI(bridge, "cli_uninstall")["ok"] == false,
                  "非目录 .local 占用时安装与卸载严格拒绝")
            #endif
        }
    } catch {
        check(false, "CLI 健康诊断夹具异常 \(error)")
    }
}

private func phase3Path() {
    let root = FileManager.default.temporaryDirectory
    #if os(Windows)
    let product = "MatchSticksDriverStaionCLI.exe"
    let separator = ";"
    #else
    let product = "MatchSticksDriverStaionCLI"
    let separator = ":"
    #endif
    let binary = root.appendingPathComponent(product)
    let search = root.path + separator + root.appendingPathComponent(".local/bin").path
    let missing = AICLIPath(home: root, executable: binary, searchPath: search,
                            fileSystem: Phase3Files(binary: false, shadowed: false))
    check((try? missing.perform(.install)) == nil, "缺少随包 CLI 不安装")
    let shadow = AICLIPath(home: root, executable: binary, searchPath: search,
                           fileSystem: Phase3Files(binary: true, shadowed: true))
    check((try? shadow.perform(.health))?["healthy"] == false, "优先路径同名程序遮蔽")
    let fake = AICLIPath(home: root, executable: root.appendingPathComponent("unexpected"), searchPath: search,
                         fileSystem: Phase3Files(binary: true, shadowed: false))
    check((try? fake.perform(.install)) == nil, "不能指定任意程序")
    #if !os(Windows)
    let fm = FileManager.default
    // #273 在私有临时目录内模拟主目录，避免继承宿主的 umask 或暴露组可写的测试路径。
    let fixture = root.resolvingSymlinksInPath().appendingPathComponent("ai-install-\(UUID().uuidString)")
    let home = fixture.appendingPathComponent("home")
    let cli = home.appendingPathComponent("MatchSticksDriverStaionCLI")
    let bin = home.appendingPathComponent(".local/bin")
    let entry = bin.appendingPathComponent("msds-ai-cli")
    let outside = fixture.appendingPathComponent("other")
    do {
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: fixture) }
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("test".utf8).write(to: cli)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let installer = AICLIPath(home: home, executable: cli, searchPath: bin.path)
        try fm.setAttributes([.posixPermissions: 0o770], ofItemAtPath: home.path)
        check((try? installer.perform(.install)) == nil && !fm.fileExists(atPath: home.appendingPathComponent(".local").path),
              "组可写的主目录必须在创建安装目录前拒绝")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        check(try installer.perform(.install)["installed"] == true, "安装受控链接")
        check(try installer.perform(.health)["onPath"] == true, "健康检查")
        check(try installer.perform(.uninstall)["installed"] == false, "卸载自己的链接")
        try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: bin.path)
        check((try? installer.perform(.install)) == nil, "拒绝可被他人改写的目录")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.path)
        try fm.createSymbolicLink(at: entry, withDestinationURL: outside)
        check((try? installer.perform(.uninstall)) == nil && AISafePath.isSymbolicLink(entry), "不动外来链接")
        try fm.removeItem(at: entry)
        try Data().write(to: entry)
        check((try? installer.perform(.install)) == nil && fm.fileExists(atPath: entry.path), "不覆盖普通文件")
        try fm.removeItem(at: bin)
        try fm.createSymbolicLink(at: bin, withDestinationURL: outside)
        check((try? installer.perform(.install)) == nil, "目录链接拒绝")
        try fm.removeItem(at: bin)
        try fm.removeItem(at: home.appendingPathComponent(".local"))
        try fm.createSymbolicLink(at: home.appendingPathComponent(".local"), withDestinationURL: outside)
        check((try? installer.perform(.install)) == nil && !fm.fileExists(atPath: outside.appendingPathComponent("bin").path), "父目录不跟随")
    } catch { check(false, "PATH 夹具 \(error)") }
    #endif
}

private func p3Wait(_ bridge: CoreBridge, _ condition: () -> Bool) -> Bool {
    let deadline = DispatchTime.now() + .seconds(3)
    repeat {
        bridge.heartbeat()
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    } while DispatchTime.now() < deadline
    return false
}

/// 夹具里的「界面线程」替身（#342、#356）。
///
/// 真实宿主由界面线程定期打心跳，控制环据此刻判定界面是否冻结（`DSClient.Configuration.heartbeatLimit`，200 毫秒）。
/// 本文件原先只在 `p3Wait` 与 `readResponse` 的轮询里替界面打点；同步的 IPC 握手与调用期间测试线程阻塞在读写上，
/// 打不了点。慢机器上一次握手就能超过上限：控制环报看门狗，桥接层按安全停机把 AI 控制暂停（`paused`），
/// 之后同一个夹具里的每个控制请求都被产品拒绝（`human_intervention`）。
///
/// 这里只补上「界面还活着」这一件事实。看门狗不动：上限、判定、停机与暂停路径都是产品原样，
/// 由 `phase3FixtureHeartbeat` 守着——替身在，阻塞超过上限也不暂停；替身一停，看门狗照常触发、照常暂停、照常拒绝。
private final class P3UIHeartbeat: @unchecked Sendable {
    private let queue = DispatchQueue(label: "DSCoreTests.P3UIHeartbeat")
    private var timer: DispatchSourceTimer?

    init(_ bridge: CoreBridge) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { bridge.heartbeat() }
        timer.resume()
        self.timer = timer
    }

    func cancel() {
        guard let timer else { return }
        self.timer = nil
        timer.cancel()
        // 等已经在执行的那一次打点返回：夹具收尾之后不再有人碰这座桥
        queue.sync {}
    }
}

/// 宿主当时的状态，用在失败信息里（#342）。只取桥接层自己的状态与事件日志，不含令牌、端点路径与对端数据。
private func p3State(_ b: CoreBridge, session: AIJSON? = nil) -> String {
    let view = callAI(b, "snapshot")["data"]
    let status = (try? AIJSON.decode(b.pollJSON())) ?? [:]
    let sessions = view["sessions"].arrayValue?.count ?? -1
    let heartbeatAge = status["heartbeatAgeMillis"].isNull ? "nil" : status["heartbeatAgeMillis"].description
    var text = "paused=\(view["paused"]) lastStop=\(view["lastStop"]) lastCommand=\(view["lastCommand"]) owner=\(view["owner"])"
        + " arbitration=\(view["arbitration"]) virtualInputNeutral=\(view["virtualInput"]["neutral"])"
        + " sessions=\(sessions) comm=\(status["commState"]) watchdogTripped=\(status["watchdogTripped"])"
        + " heartbeatAgeMs=\(heartbeatAge)"
    if let session { text += " session=\(session)" }
    let log = status["logs"].arrayValue?.compactMap(\.stringValue) ?? []
    return text + " events=\(p3RedactedTail(log))"
}

/// 事件日志的末尾几行，路径一律换成占位符。
private func p3RedactedTail(_ lines: [String]) -> [String] {
    lines.suffix(8).map { line in
        line.replacingOccurrences(of: #"[A-Za-z]:\\[^\s"']+|\\\\[^\s"']+|(?:^|(?<=\s))/(?:[\w.\-]+/)+[\w.\-]+"#,
                                  with: "<路径>", options: .regularExpression)
    }
}

private func p3HostFixture(_ policy: AIJSON, heartbeat: ((P3UIHeartbeat) -> Void)? = nil,
                           body: (CoreBridge, AILocalEndpoint, String, AISimRobot) throws -> Void) {
    #if os(Windows)
    let dir = aiTempDirectory("phase3")
    let socket = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Test-\(UUID().uuidString)")
    #else
    guard let dir = aiShortTempDirectory("phase3") else { check(false, "没有临时目录"); return }
    let socket = AILocalEndpoint(address: dir.path + "/ai-cli.sock")
    #endif
    defer { try? FileManager.default.removeItem(at: dir) }
    let robot = AISimRobot()
    do {
        try robot.start()
        defer { robot.stop() }
        guard let endpoint = robot.endpoint else { check(false, "无仿真端点"); return }
        let client = DSClient()
        client.updateConfig { c in
            c.controlPort = endpoint.controlPort
            c.responsePort = 0
            c.tcpPort = 0
        }
        let token = dir.appendingPathComponent("ai-cli.token").path
        #if os(Windows)
        let product = "MatchSticksDriverStaionCLI.exe"
        #else
        let product = "MatchSticksDriverStaionCLI"
        #endif
        let cli = AICLIPath(home: dir, executable: dir.appendingPathComponent(product), searchPath: "",
                            fileSystem: Phase3Files(binary: false, shadowed: false))
        let options = AIDesktopConfiguration(endpoint: socket, tokenFile: token, auditDirectory: dir,
                                              ntPort: endpoint.ntPort, cli: cli)
        let b = CoreBridge(client: client, ai: options)
        // 界面线程的替身从这一刻起打心跳；夹具退出时桥先停，它随后收掉
        let ui = P3UIHeartbeat(b)
        defer { ui.cancel() }
        heartbeat?(ui)
        p3Ready(b)
        _ = b.configure(team: 0, manualIP: p3Host, protocolKind: 0)
        b.start()
        defer { b.stop() }
        guard p3Wait(b, { (try? AIJSON.decode(b.pollJSON()))?["robot"]["hasRobotCode"] == true }) else {
            check(false, "本机仿真未就绪"); return
        }
        check(callAI(b, "policy_update", policy)["ok"] == true, "开启仿真策略")
        let listen = callAI(b, "listen")
        guard listen["ok"] == true else { check(false, "IPC 启动失败 \(listen)"); return }
        do {
            try body(b, socket, token, robot)
        } catch {
            // 夹具还在运行时取状态：桥停了之后 paused 与 lastStop 已经被收尾改写
            check(false, "IPC 夹具 \(error)（\(p3State(b))）")
        }
    } catch { check(false, "IPC 夹具 \(error)") }
}

private func p3Fixture(_ policy: AIJSON, body: (CoreBridge, AIIPCClient, AISimRobot) throws -> Void) {
    p3HostFixture(policy) { b, socket, token, robot in
        var config = AIIPCClient.Options()
        config.tokenFilePath = token
        let ipc = AIIPCClient(endpoint: socket, options: config)
        try ipc.connect()
        defer { ipc.close() }
        try body(b, ipc, robot)
    }
}

private final class P3RawSession {
    let stream: AILocalStream
    let framer: AILineFramer
    let sessionID: String

    init(endpoint: AILocalEndpoint, tokenPath: String, client: String = "raw-test") throws {
        let token = try AITokenFile.read(atPath: tokenPath, expectedBytes: AIIPC.tokenByteCount)
        let stream = try AILocalDialer.connect(to: endpoint, timeoutMs: 2_000)
        let framer = AILineFramer(stream: stream, maximumLineBytes: AIIPC.defaultMaximumLineBytes)
        let hello = AIIPC.Hello.frame(token: token, id: .int(0), client: client, clientVersion: "0.1.0")
        guard framer.writeLine(Data(AIJSON.encodeToString(hello).utf8), timeoutMs: 2_000),
              case .line(let line) = framer.readLine(timeoutMs: 2_000),
              let reply = (try? AIJSON.decode(line, maxDepth: 32)).flatMap({ AIIPCResponse(json: $0) }),
              reply.ok, let sid = reply.result["session"].stringValue else {
            stream.close()
            throw AIIPCClient.Failure.protocolError("raw_handshake_failed")
        }
        self.stream = stream
        self.framer = framer
        self.sessionID = sid
    }

    deinit {
        stream.close()
    }

    @discardableResult
    func sendRequest(id: Int64, method: String, params: AIJSON = [:]) -> Bool {
        let request = AIIPCRequest(id: .int(id), method: method, params: params)
        return framer.writeLine(Data(AIJSON.encodeToString(request.json).utf8), timeoutMs: 2_000)
    }

    @discardableResult
    func sendRaw(_ data: Data, timeoutMs: Int = 500) -> Bool {
        stream.write(data, timeoutMs: timeoutMs)
    }

    func readResponse(bridge: CoreBridge, timeoutMs: Int = 2_500) -> AIIPCResponse? {
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        while DispatchTime.now() < deadline {
            bridge.heartbeat()
            switch framer.readLine(timeoutMs: 50) {
            case .timedOut:
                continue
            case .line(let line):
                guard let json = try? AIJSON.decode(line, maxDepth: 64) else { return nil }
                return AIIPCResponse(json: json)
            case .closed, .failed, .tooLarge:
                return nil
            }
        }
        return nil
    }

    func assertClosedAfterSendingReadOnly(bridge: CoreBridge, id: Int64) -> Bool {
        bridge.heartbeat()
        let request = AIIPCRequest(id: .int(id), method: "status", params: [:])
        _ = framer.writeLine(Data(AIJSON.encodeToString(request.json).utf8), timeoutMs: 250)
        let deadline = DispatchTime.now() + .milliseconds(2_500)
        while DispatchTime.now() < deadline {
            bridge.heartbeat()
            switch framer.readLine(timeoutMs: 50) {
            case .timedOut:
                continue
            case .closed, .failed:
                return true
            case .line, .tooLarge:
                return false
            }
        }
        return false
    }

    func close() {
        stream.close()
    }
}

/// 发控制请求之前先核对夹具没有停在安全停机上（#356）。AI 控制一旦被暂停，同一个夹具里后面的控制请求
/// 全部被拒绝，成片的断言跟着红，日志里看不出起因。这里红了就带着宿主当时的状态结束该场景，不往下演。
/// 不替人工恢复：暂停只能由人解除，夹具代为 resume 等于把一次安全停机当作没发生。
private func p3NotPaused(_ b: CoreBridge, _ scenario: String) -> Bool {
    let paused = callAI(b, "snapshot")["data"]["paused"] == true
    check(!paused, "\(scenario)：控制请求发出之前夹具已被安全停机暂停，这个场景往下无从验证（\(p3State(b))）")
    return !paused
}

private func phase3ApprovalSessionLifecycle() {
    // #275 场景 1：审批等待期对端插队发送只读请求，服务端应回错误帧、立即断开并释放会话名额，不再提供只读服务。
    p3HostFixture(p3Ask) { b, socket, token, _ in
        let raw = try P3RawSession(endpoint: socket, tokenPath: token, client: "pipeliner")
        defer { raw.close() }
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["sessions"].arrayValue?.count == 1
                && callAI(b, "cli_health")["data"]["authenticatedSessions"] == 1
        }, "插队前监控列表与认证会话数一致")
        guard p3NotPaused(b, "#275 场景 1") else { return }
        check(raw.sendRequest(id: 1, method: "enable", params: ["duration": 3]), "发出待审批使能请求")
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["pending"].arrayValue?.count == 1
        }, "使能请求进入待审批队列")
        check(raw.sendRequest(id: 2, method: "status"), "审批等待期插队发送只读请求")
        let reply = raw.readResponse(bridge: b, timeoutMs: 2_500)
        check(reply?.id == .int(1) && reply?.ok == false && reply?.errorCode == .abortedByHuman
              && reply?.denial?.reason == "approval_connection_closed",
              "插队后原审批请求收到 approval_connection_closed")
        check(raw.assertClosedAfterSendingReadOnly(bridge: b, id: 3),
              "插队后底层连接已由宿主终止，不再响应后续只读请求")
        check(!b.currentSnapshot.control.enabled, "插队后保持失能")
        check(p3Wait(b) {
            let snap = callAI(b, "snapshot")["data"]
            let health = callAI(b, "cli_health")["data"]
            return snap["sessions"].arrayValue?.isEmpty == true
                && snap["pending"].arrayValue?.isEmpty == true
                && health["authenticatedSessions"] == 0
        }, "插队后监控列表、待审批队列与认证会话数同步清空")
        check(p3Wait(b) {
            let exported = callAI(b, "audit_export")["data"]["jsonl"].stringValue ?? ""
            return exported.contains("approval_connection_closed") && exported.contains("session.end")
        }, "审计记录包含审批中止与会话结束")
    }

    // #275 场景 2：已持有效使能租约的会话，在等待 input.set 审批期间插队，必须同步失能、撤租、清审批并断链。
    p3HostFixture(p3Ask) { b, socket, token, robot in
        let raw = try P3RawSession(endpoint: socket, tokenPath: token, client: "leased-pipeliner")
        defer { raw.close() }
        guard p3NotPaused(b, "#275 场景 2") else { return }
        check(raw.sendRequest(id: 10, method: "enable", params: ["duration": 5]), "发起使能审批")
        var enableID: AIJSON = .null
        check(p3Wait(b) {
            enableID = callAI(b, "snapshot")["data"]["pending"].arrayValue?.first?["id"] ?? .null
            return !enableID.isNull
        }, "使能进入待审批")
        check(callAI(b, "decide", ["requestId": enableID, "approve": true])["ok"] == true, "人工批准使能")
        let enableReply = raw.readResponse(bridge: b, timeoutMs: 2_500)
        check(enableReply?.id == .int(10) && enableReply?.ok == true, "使能获批")
        check(b.currentSnapshot.control.enabled && p3Wait(b) { robot.isEnabledNow }, "仿真机器人已使能")

        check(raw.sendRequest(id: 11, method: "input.set", params: ["axes": [0.5], "buttons": 1]),
              "持租约期间发起输入审批")
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["pending"].arrayValue?.count == 1
        }, "输入请求进入待审批")
        check(raw.sendRequest(id: 12, method: "policy"), "持租约等待输入审批时插队")
        let inputReply = raw.readResponse(bridge: b, timeoutMs: 2_500)
        check(inputReply?.id == .int(11) && inputReply?.ok == false
              && inputReply?.denial?.reason == "approval_connection_closed",
              "持租约插队返回 approval_connection_closed")
        check(raw.assertClosedAfterSendingReadOnly(bridge: b, id: 13), "持租约插队后连接终止")
        p3AssertStopped(b)
        check(p3Wait(b) {
            !robot.isEnabledNow
                && callAI(b, "snapshot")["data"]["sessions"].arrayValue?.isEmpty == true
                && callAI(b, "snapshot")["data"]["owner"].isNull
                && callAI(b, "cli_health")["data"]["authenticatedSessions"] == 0
        }, "持租约插队后仿真失能、租约持有人与监控列表清空")
    }

    // #275 场景 3：审批等待期的畸形帧、超限帧与对端直接断开，均应清理审批、终止连接并释放名额。
    p3HostFixture(p3Ask) { b, socket, token, _ in
        let malformed = try P3RawSession(endpoint: socket, tokenPath: token, client: "malformed")
        defer { malformed.close() }
        guard p3NotPaused(b, "#275 场景 3 畸形行") else { return }
        check(malformed.sendRequest(id: 1, method: "enable", params: ["duration": 3]), "畸形帧用例发起审批")
        check(p3Wait(b) { callAI(b, "snapshot")["data"]["pending"].arrayValue?.count == 1 }, "畸形帧用例入队")
        check(malformed.sendRaw(Data("not-json\n".utf8)), "发送畸形行")
        let malformedReply = malformed.readResponse(bridge: b, timeoutMs: 2_500)
        check(malformedReply?.ok == false && malformedReply?.denial?.reason == "approval_connection_closed",
              "畸形行触发 approval_connection_closed")
        check(malformed.assertClosedAfterSendingReadOnly(bridge: b, id: 2), "畸形行后连接终止")
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["sessions"].arrayValue?.isEmpty == true
                && callAI(b, "snapshot")["data"]["pending"].arrayValue?.isEmpty == true
        }, "畸形行后会话与审批清空")

        let prePipelined = try P3RawSession(endpoint: socket, tokenPath: token, client: "pre-pipelined")
        defer { prePipelined.close() }
        guard p3NotPaused(b, "#275 场景 3 同包预插队") else { return }
        let firstLine = AIJSON.encodeToString(AIIPCRequest(id: .int(1), method: "enable", params: ["duration": 3]).json)
        let secondLine = AIJSON.encodeToString(AIIPCRequest(id: .int(2), method: "mode.set", params: ["mode": "teleop"]).json)
        check(prePipelined.sendRaw(Data((firstLine + "\n" + secondLine + "\n").utf8), timeoutMs: 2_000),
              "同包预插队发送两条控制请求")
        let preReply = prePipelined.readResponse(bridge: b, timeoutMs: 2_500)
        check(preReply?.id == .int(1) && preReply?.ok == false && preReply?.denial?.reason == "approval_connection_closed",
              "同包预插队触发 approval_connection_closed")
        check(prePipelined.assertClosedAfterSendingReadOnly(bridge: b, id: 3), "同包预插队后连接终止")
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["sessions"].arrayValue?.isEmpty == true
                && callAI(b, "snapshot")["data"]["pending"].arrayValue?.isEmpty == true
        }, "同包预插队后会话与审批清空")

        let dropper = try P3RawSession(endpoint: socket, tokenPath: token, client: "dropper")
        guard p3NotPaused(b, "#275 场景 3 直接断开") else { dropper.close(); return }
        check(dropper.sendRequest(id: 1, method: "enable", params: ["duration": 3]), "直接断开用例发起审批")
        check(p3Wait(b) { callAI(b, "snapshot")["data"]["pending"].arrayValue?.count == 1 }, "直接断开用例入队")
        dropper.close()
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["sessions"].arrayValue?.isEmpty == true
                && callAI(b, "snapshot")["data"]["pending"].arrayValue?.isEmpty == true
                && callAI(b, "cli_health")["data"]["authenticatedSessions"] == 0
        }, "对端直接断开后审批与会话清空")
    }

    // #275 场景 4：4 个满编会话全部插队且客户端不主动关闭句柄，服务端仍应释放全部 4 个名额供第 5 个正常会话接入。
    p3HostFixture(p3Ask) { b, socket, token, _ in
        var stubborn: [P3RawSession] = []
        defer { for item in stubborn { item.close() } }
        for index in 0..<4 {
            stubborn.append(try P3RawSession(endpoint: socket, tokenPath: token, client: "slot-\(index)"))
        }
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["sessions"].arrayValue?.count == 4
                && callAI(b, "cli_health")["data"]["authenticatedSessions"] == 4
        }, "4 个会话占满并发上限")

        var overflowConfig = AIIPCClient.Options()
        overflowConfig.tokenFilePath = token
        let overflow = AIIPCClient(endpoint: socket, options: overflowConfig)
        do {
            try overflow.connect()
            overflow.close()
            check(false, "满编 4 会话时第 5 条连接应被拒绝")
        } catch AIIPCClient.Failure.denied(let denial) {
            check(denial.code == .rateLimited && denial.reason == "too_many_sessions",
                  "满编 4 会话时第 5 条连接收到 too_many_sessions")
        } catch {
            check(false, "满编拒绝返回了非预期错误 \(error)")
        }

        guard p3NotPaused(b, "#275 场景 4") else { return }
        for (index, item) in stubborn.enumerated() {
            check(item.sendRequest(id: Int64(index + 1), method: "enable", params: ["duration": 3]),
                  "槽位 \(index) 发起审批")
        }
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["pending"].arrayValue?.count == 4
        }, "4 条待审批请求全部入队")
        for (index, item) in stubborn.enumerated() {
            check(item.sendRequest(id: Int64(100 + index), method: "status"), "槽位 \(index) 插队")
        }
        // 先在各槽位读完错误帧，再逐个探测连接关闭，避免 Windows closeGraceMs 在串行等待中提前丢弃后续槽位的未读错误帧。
        for (index, item) in stubborn.enumerated() {
            let reply = item.readResponse(bridge: b, timeoutMs: 2_500)
            check(reply?.ok == false && reply?.denial?.reason == "approval_connection_closed",
                  "槽位 \(index) 收到 approval_connection_closed")
        }
        for (index, item) in stubborn.enumerated() {
            check(item.assertClosedAfterSendingReadOnly(bridge: b, id: Int64(200 + index)),
                  "槽位 \(index) 连接已被宿主关闭")
        }
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["sessions"].arrayValue?.isEmpty == true
                && callAI(b, "snapshot")["data"]["pending"].arrayValue?.isEmpty == true
                && callAI(b, "cli_health")["data"]["authenticatedSessions"] == 0
        }, "4 条插队连接全部从监控与审批中清空")

        // 不关闭 stubborn[0..<4] 客户端句柄，验证宿主侧 activeSessions 名额已真实释放。
        var freshConfig = AIIPCClient.Options()
        freshConfig.tokenFilePath = token
        var freshClient: AIIPCClient?
        let connectedFifth = p3Wait(b) {
            let candidate = AIIPCClient(endpoint: socket, options: freshConfig)
            if (try? candidate.connect()) != nil {
                freshClient = candidate
                return true
            }
            return false
        }
        defer { freshClient?.close() }
        check(connectedFifth, "旧句柄未关时第 5 个正常会话仍可成功接入")
        if let fresh = freshClient {
            let status = try fresh.call("status")
            check(status["snapshot"]["connected"] == true, "第 5 个正常会话只读正常")
            check(p3Wait(b) {
                callAI(b, "snapshot")["data"]["sessions"].arrayValue?.count == 1
                    && callAI(b, "cli_health")["data"]["authenticatedSessions"] == 1
            }, "第 5 个正常会话在监控与健康检查中准确计数为 1")
        }
    }

    // #275 场景 5：并发隔离与竞态——异常会话插队不得影响正常并行会话，且与人工批准并发时不出现幽灵使能。
    p3HostFixture(p3Ask) { b, socket, token, _ in
        var goodConfig = AIIPCClient.Options()
        goodConfig.tokenFilePath = token
        let healthy = AIIPCClient(endpoint: socket, options: goodConfig)
        try healthy.connect()
        defer { healthy.close() }
        let bad = try P3RawSession(endpoint: socket, tokenPath: token, client: "bad-peer")
        defer { bad.close() }
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["sessions"].arrayValue?.count == 2
                && callAI(b, "cli_health")["data"]["authenticatedSessions"] == 2
        }, "并发双会话均上线")
        guard p3NotPaused(b, "#275 场景 5") else { return }

        let goodDone = DispatchSemaphore(value: 0)
        var goodSucceeded = false
        DispatchQueue.global().async {
            if (try? healthy.call("mode.set", params: ["mode": "teleop"])) != nil {
                goodSucceeded = true
            }
            goodDone.signal()
        }
        check(bad.sendRequest(id: 1, method: "enable", params: ["duration": 3]), "异常会话发起使能审批")
        check(p3Wait(b) {
            callAI(b, "snapshot")["data"]["pending"].arrayValue?.count == 2
        }, "双会话各有一条待审批项")

        check(bad.sendRequest(id: 2, method: "status"), "异常会话插队")
        let badReply = bad.readResponse(bridge: b, timeoutMs: 2_500)
        check(badReply?.ok == false && badReply?.denial?.reason == "approval_connection_closed",
              "仅异常会话收到 approval_connection_closed")
        check(bad.assertClosedAfterSendingReadOnly(bridge: b, id: 3), "异常会话连接终止")

        var remainingID: AIJSON = .null
        check(p3Wait(b) {
            let snap = callAI(b, "snapshot")["data"]
            let pending = snap["pending"].arrayValue ?? []
            let sessions = snap["sessions"].arrayValue ?? []
            if pending.count == 1, sessions.count == 1, pending[0]["request"]["method"] == "mode.set" {
                remainingID = pending[0]["id"]
                return true
            }
            return false
        }, "仅清理异常会话与待审批，保留正常会话及其待审批项")
        check(callAI(b, "decide", ["requestId": remainingID, "approve": true])["ok"] == true,
              "批准保留的正常会话请求")
        check(goodDone.wait(timeout: .now() + 2) == .success && goodSucceeded,
              "正常会话审批正常完成")
        check((try? healthy.call("status")["snapshot"]["connected"]) == true,
              "正常会话后续只读继续工作")
        check((try? healthy.call("policy")["configuredLevel"]) == "askBeforeAct",
              "正常会话 policy 只读继续工作")

        // 并发竞态：人工批准与对端插队同时触发时，绝不可出现已摘除会话但机器人使能的幽灵状态。
        for round in 0..<6 {
            let racer = try P3RawSession(endpoint: socket, tokenPath: token, client: "racer-\(round)")
            defer { racer.close() }
            guard p3NotPaused(b, "竞态第 \(round) 轮") else { return }
            check(racer.sendRequest(id: 1, method: "enable", params: ["duration": 3]), "竞态第 \(round) 轮发起使能")
            var raceID: AIJSON = .null
            check(p3Wait(b) {
                let pending = callAI(b, "snapshot")["data"]["pending"].arrayValue ?? []
                if let item = pending.first(where: { $0["request"]["session"].stringValue == racer.sessionID }) {
                    raceID = item["id"]
                    return true
                }
                return false
            }, "竞态第 \(round) 轮入队")
            let gate = DispatchSemaphore(value: 0)
            let decideDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                _ = gate.wait(timeout: .now() + 2)
                _ = callAI(b, "decide", ["requestId": raceID, "approve": true])
                decideDone.signal()
            }
            gate.signal()
            _ = racer.sendRequest(id: 2, method: "status")
            let raceReply = racer.readResponse(bridge: b, timeoutMs: 2_500)
            _ = decideDone.wait(timeout: .now() + 2)
            if raceReply?.ok == true {
                // 若批准抢先完成，随后插队的 status 应正常收到，然后主动失能并关连接恢复下一轮
                let follow = racer.readResponse(bridge: b, timeoutMs: 2_500)
                check(follow?.id == .int(2) && follow?.ok == true, "竞态批准胜出时后续只读正常")
                check(racer.sendRequest(id: 3, method: "disable"), "竞态批准胜出后失能")
                _ = racer.readResponse(bridge: b, timeoutMs: 2_500)
                racer.close()
            } else {
                check(raceReply?.denial?.reason == "approval_connection_closed",
                      "竞态插队胜出返回 approval_connection_closed")
                check(racer.assertClosedAfterSendingReadOnly(bridge: b, id: 3), "竞态插队胜出后连接关闭")
                check(!b.currentSnapshot.control.enabled, "竞态插队胜出绝不残留使能")
            }
            check(p3Wait(b) {
                let snap = callAI(b, "snapshot")["data"]
                let robotEnabled = (try? AIJSON.decode(b.pollJSON()))?["robot"]["enabled"] == true
                return snap["sessions"].arrayValue?.count == 1
                    && snap["pending"].arrayValue?.isEmpty == true
                    && !b.currentSnapshot.control.enabled
                    && !robotEnabled
            }, "竞态第 \(round) 轮结束状态干净且仅保留 healthy")
        }
    }

    // #275 场景 6：正常只读流程（含只读模式下的流水线请求）不受影响。
    p3HostFixture(["level": "readOnly"]) { b, socket, token, _ in
        let raw = try P3RawSession(endpoint: socket, tokenPath: token, client: "readonly-ok")
        defer { raw.close() }
        check(raw.sendRequest(id: 1, method: "status") && raw.sendRequest(id: 2, method: "policy"),
              "只读模式连续发送两条只读请求")
        let first = raw.readResponse(bridge: b, timeoutMs: 2_500)
        let second = raw.readResponse(bridge: b, timeoutMs: 2_500)
        check(first?.id == .int(1) && first?.ok == true && first?.result["snapshot"]["connected"] == true,
              "只读模式第一条 status 正常返回")
        check(second?.id == .int(2) && second?.ok == true && second?.result["configuredLevel"] == "readOnly",
              "只读模式第二条 policy 正常返回")
        check(callAI(b, "snapshot")["data"]["sessions"].arrayValue?.count == 1
              && callAI(b, "cli_health")["data"]["authenticatedSessions"] == 1,
              "只读连接在监控与健康检查中保持一致")
    }

    // #279：审批等待期对端压过来越过单行上限的无换行字节。宿主每 20 毫秒看一眼对端，这一眼必须读得进新字节。
    // 修复前缓冲一压到接近上限，这一眼就花在把缓冲从头重找一遍上，到不了读流：超限报不出来、对端关闭也看不见，
    // 要等 30 秒审批到期才断。
    p3HostFixture(p3Ask) { b, socket, token, _ in
        let flooder = try P3RawSession(endpoint: socket, tokenPath: token, client: "flooder")
        defer { flooder.close() }
        guard p3NotPaused(b, "#279 超限帧") else { return }
        check(flooder.sendRequest(id: 1, method: "enable", params: ["duration": 3]), "超限帧用例发起审批")
        check(p3Wait(b) { callAI(b, "snapshot")["data"]["pending"].arrayValue?.count == 1 }, "超限帧用例入队")
        // 对端持续写 17 个 64 KiB 的块（1 MiB + 64 KiB，都没有换行符）。放在别的线程上写：
        // 宿主读得慢的时候写会阻塞在内核缓冲上，不能挡着测试线程收应答
        let written = AITestCell<Int>()
        let writerDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var blocks = 0
            let block = Data(repeating: 0x61, count: 64 * 1024)
            while blocks < 17, flooder.sendRaw(block, timeoutMs: 5_000) { blocks += 1 }
            written.store(blocks)
            writerDone.signal()
        }
        let floodReply = flooder.readResponse(bridge: b, timeoutMs: 2_500)
        check(floodReply?.id == .int(1) && floodReply?.ok == false
              && floodReply?.denial?.reason == "approval_connection_closed",
              "审批等待期收到超限帧，原审批请求随即收到 approval_connection_closed（实际 \(String(describing: floodReply?.denial?.reason))）")
        check(flooder.assertClosedAfterSendingReadOnly(bridge: b, id: 2), "超限帧后连接终止")
        check(!b.currentSnapshot.control.enabled, "超限帧后保持失能")
        check(p3Wait(b) {
            let snap = callAI(b, "snapshot")["data"]
            let health = callAI(b, "cli_health")["data"]
            return snap["sessions"].arrayValue?.isEmpty == true
                && snap["pending"].arrayValue?.isEmpty == true
                && health["authenticatedSessions"] == 0
        }, "超限帧后监控列表、待审批队列与认证会话数同步清空")
        check(p3Wait(b) {
            let exported = callAI(b, "audit_export")["data"]["jsonl"].stringValue ?? ""
            return exported.contains("approval_connection_closed") && exported.contains("session.end")
        }, "审计记录包含审批中止与会话结束")
        _ = writerDone.wait(timeout: .now() + 6)
    }
}

private func phase3ApprovalIPC() {
    p3Fixture(p3Ask) { b, ipc, _ in
        for method in ["policy_set", "estop_reset", "ai_decide", "approval.approve", "ai_pause", "ai_cutoff"] {
            check((try? ipc.call(method)) == nil, "IPC 无 \(method)")
        }
        check((try? ipc.call("enable", params: ["duration":2,"approved":true])) == nil, "伪造批准无效")
        for operation in ["reject", "approve", "pause", "cutoff"] {
            let done = DispatchSemaphore(value: 0)
            let success = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                if (try? ipc.call("enable", params: ["duration":3])) != nil { success.signal() }
                done.signal()
            }
            var id: AIJSON = .null
            check(p3Wait(b) {
                id = callAI(b,"snapshot")["data"]["pending"].arrayValue?.first?["id"] ?? .null
                return !id.isNull
            }, "实际请求进入审批队列 \(operation)")
            check(!b.currentSnapshot.control.enabled, "批准之前失能")
            if operation == "reject" || operation == "approve" {
                let args: AIJSON = ["requestId":id, "approve":.bool(operation == "approve")]
                check(callAI(b,"decide",args)["ok"] == true, "人工决定")
                check(callAI(b,"decide",args)["ok"] == false, "过期卡片拒绝")
            } else {
                check(callAI(b,operation)["ok"] == true, "作废审批")
            }
            check(done.wait(timeout: .now() + 2) == .success, "等待者结束")
            check((success.wait(timeout: .now()) == .success) == (operation == "approve"), "仅放行一次")
            if operation == "approve" {
                check(b.currentSnapshot.control.enabled, "审批落到宿主")
                let end = try ipc.call("disable")
                check(end["disabled"] == true && end["byOwner"] == true, "保持失能响应契约")
                let settled = try ipc.call("status")["snapshot"]
                check(settled["lease"].isNull && settled["lastEnd"]["leaseId"] == end["leaseId"], "失能后状态保留上次租约结束事件")
                check(p3Wait(b) { (try? AIJSON.decode(b.pollJSON()))?["robot"]["enabled"] == false }, "等待回报失能")
            }
            check(callAI(b,"snapshot")["data"]["pending"].arrayValue?.isEmpty == true, "无旧卡片")
            if operation == "pause" { _ = callAI(b,"resume") }
        }
    }
}

private func phase3Loopback() {
    p3Fixture(p3Sim) { b, ipc, robot in
        let params: AIJSON = ["duration":3]
        let sticks: AIJSON = ["axes":[0.9,-0.8],"buttons":3,"povs":[90]]
        for n in [1,2] {
            _ = try ipc.call("nt.set", params: ["topic":"/Tuning/kP","type":"double","value":.int(Int64(n))])
        }
        let writes = callAI(b,"snapshot")["data"]["ntWrites"].arrayValue
        check(writes?.count == 2 && writes?.last?["before"]["value"].doubleValue == 1 &&
              writes?.last?["after"]["value"].doubleValue == 2, "真实 NT4 前后值")
        let armed = try ipc.call("enable",params:params)
        check(armed["status"]["lease"]["id"].intValue != nil, "真实使能租约")
        let renewal = try ipc.call("lease.renew", params: ["leaseId":armed["status"]["lease"]["id"]])
        check(renewal["status"]["lease"]["id"] == armed["status"]["lease"]["id"], "租约续期保留持有人")
        _ = try ipc.call("input.set",params:sticks)
        check(p3Wait(b) { robot.isEnabledNow && robot.joysticks.first?.axes.first.map { $0 > 0 && $0 <= 0.26 } == true }, "仿真端收到限幅输入")
        let view = callAI(b,"snapshot")["data"]
        let wire = view["inputHistory"].arrayValue?.last?["sent"]["axes"].arrayValue?.first?.doubleValue
        check(wire == robot.joysticks.first?.axes.first.map(Double.init) && wire != nil, "实际发送值含 NI 量化")
        let health = callAI(b, "cli_health")["data"]
        check(health["healthy"] == false && health["listening"] == true && health["authenticatedSessions"] == 1 && health["tokenReady"] == true,
              "健康检查关联本机连接和受保护凭据")
        check(view["sessions"].arrayValue?.count == 1 && view["lease"]["leaseSecondsRemaining"].doubleValue != nil, "会话与倒计时")
        check(view["inputHistory"].arrayValue?.last?["requested"]["axes"].arrayValue?.first?.doubleValue == 0.9 &&
              view["inputHistory"].arrayValue?.last?["applied"]["axes"].arrayValue?.first?.doubleValue == 0.25, "请求与实际限幅对照")
        check(callAI(b,"policy_update",["level":"simOnly","guardrails":["requirePerEnableApproval":false]])["ok"] == false, "拒绝放松限幅")
        check(callAI(b,"policy_update",["level":"readOnly"])["ok"] == true, "收紧放行")
        p3AssertStopped(b)
        check(p3Wait(b) { !robot.isEnabledNow && robot.joysticks.allSatisfy { $0.buttons == 0 && $0.axes.allSatisfy { $0 == 0 } } }, "真实失能归零")
        check(callAI(b,"audit_page",["limit":0])["ok"] == false && callAI(b,"audit_export",["limit":101])["ok"] == false,
              "审计读取数量受限")
        check(callAI(b,"audit_export",["path":"file"])["ok"] == false, "导出不接受写入路径")
        let page = callAI(b,"audit_page",["limit":2])["data"]
        let next = callAI(b,"audit_export",["before":page["nextBefore"], "limit":2])["data"]
        check(page["records"].arrayValue?.count == 2 && next["jsonl"].stringValue?.split(separator:"\n").count == 2, "日志分页导出")
        check(!next.description.contains("ai-cli.token"), "日志不含凭据")
        check(p3Wait(b) {
            let exported = callAI(b,"audit_export")["data"]["jsonl"].stringValue ?? ""
            return exported.contains("lease.event") && !exported.contains("ai-cli.sock")
        }, "撤权进入审计流且不导出宿主本地端点")
    }
    let stops: [(String,(CoreBridge, AIIPCClient)->Void)] = [
        ("pause",{ b,_ in _ = callAI(b,"pause") }),
        ("cutoff",{ b,_ in _ = callAI(b,"cutoff") }),
        ("global",{ b,_ in b.setGlobalStopState(.listenerUnavailable) }),
        ("monitor",{ b,_ in b.setLifecycleMonitor(.unavailable) }),
        ("practiceStop",{ b,_ in b.practiceStop() }),
        ("globalKey",{ b,_ in _ = b.handleStopKey(.space,source:.global,textFocused:true,commandModified:true) }),
        ("lowerLimit",{ b,_ in _ = callAI(b, "policy_update",
            ["level":"simOnly", "guardrails":["maxStickMagnitude":0.1, "requirePerEnableApproval":false]]) }),
        ("estop",{ b,_ in b.triggerEstop() }),
        ("remote",{ b,_ in var robot = RobotStatus(); robot.estop = true
            if let packet = NICodec.decodeResponse(Data([0,1,NICodec.commVersion,robot.raw,0,12,0,0])) {
                b.handleClientEvent(.response(packet))
            } }),
        ("lost",{ b,_ in b.handleClientEvent(.commState(.searching)) }),
        ("watchdog",{ b,_ in b.handleClientEvent(.watchdogTripped(frozenSeconds: 1)) }),
        ("physical",{ b,_ in _ = b.pushJoysticks(json: #"[{"axes":[1],"buttons":0,"buttonCount":0}]"#) }),
        ("quit",{ b,_ in b.lifecycleDisable(reason:.appQuit) }),
        ("sleep",{ b,_ in b.lifecycleDisable(reason:.systemSleep) }),
        ("lock",{ b,_ in b.lifecycleDisable(reason:.screenLocked) }),
        ("session",{ b,ipc in ipc.close(); check(p3Wait(b) { !b.currentSnapshot.control.enabled }, "会话断开") })
    ]
    for (name,stop) in stops {
        p3Fixture(p3Sim) { b,ipc,_ in
            let session = ipc.handshake?["session"]
            var step = "enable"
            do {
                _ = try ipc.call("enable",params:["duration":3])
                step = "input.set"
                _ = try ipc.call("input.set",params:["axes":[1],"buttons":1])
            } catch {
                // 哪一轮、哪个方法被拒，宿主当时的状态与事件顺序（#342）；令牌、端点路径与对端数据不进来
                check(false, "停机轮「\(name)」的 \(step) 被拒：\(error)（\(p3State(b, session: session))）")
                return
            }
            check(b.currentSnapshot.control.enabled, "\(name) 前置（\(p3State(b, session: session))）")
            stop(b,ipc)
            p3AssertStopped(b)
        }
    }
}

// #342 / #356：夹具替界面线程打心跳。看门狗的上限、判定、停机与暂停路径都是产品原样，这里两头都守：
// 替身在，测试线程阻塞超过上限也不触发、不暂停；替身一停，同一处阻塞照常触发、照常暂停，控制请求照常被拒。
private func phase3FixtureHeartbeat() {
    let limit = DSClient.Configuration().heartbeatLimit
    p3HostFixture(p3Sim) { b,_,_,_ in
        // 测试线程只顾阻塞（相当于一次很慢的同步 IPC 调用），自己不打点
        Thread.sleep(forTimeInterval: limit * 3)
        let status = (try? AIJSON.decode(b.pollJSON())) ?? [:]
        let view = callAI(b, "snapshot")["data"]
        check(status["watchdogTripped"] != true, "测试线程阻塞超过心跳上限：替身在打点，看门狗没有触发（\(p3State(b))）")
        check(view["paused"] != true, "测试线程阻塞超过心跳上限：AI 控制没有被暂停（\(p3State(b))）")
    }
    p3HostFixture(p3Sim, heartbeat: { $0.cancel() }) { b,socket,token,_ in
        var config = AIIPCClient.Options()
        config.tokenFilePath = token
        let ipc = AIIPCClient(endpoint: socket, options: config)
        try ipc.connect()
        defer { ipc.close() }
        Thread.sleep(forTimeInterval: limit * 3)
        let view = callAI(b, "snapshot")["data"]
        check(view["paused"] == true && view["lastStop"] == "watchdog",
              "替身停掉后同一处阻塞：看门狗触发并暂停 AI 控制（\(p3State(b, session: ipc.handshake?["session"]))）")
        do {
            _ = try ipc.call("enable", params: ["duration": 3])
            check(false, "看门狗停机之后控制请求不得放行（\(p3State(b))）")
        } catch AIIPCClient.Failure.host(let denial) {
            check(denial.code == .abortedByHuman && denial.reason == "human_intervention",
                  "看门狗停机之后控制请求被拒：\(denial.code.rawValue) \(denial.reason)")
        } catch {
            check(false, "看门狗停机之后的控制请求抛了别的错：\(error)（\(p3State(b))）")
        }
    }
}

private func p3AssertStopped(_ b: CoreBridge) {
    check(!b.currentSnapshot.control.enabled, "同步失能")
    let view = callAI(b,"snapshot")["data"]
    check(view["lease"]["activeLease"].isNull && view["pending"].arrayValue?.isEmpty == true &&
          view["virtualInput"]["neutral"] == true, "租约失效、审批清空、虚拟输入归零")
}

private func phase3Endpoint() {
    #if os(Windows)
    let dir = aiTempDirectory("phase3ipc")
    let endpoint = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-Test-\(UUID().uuidString)")
    #else
    guard let dir = aiShortTempDirectory("p3ipc") else { check(false, "临时目录"); return }
    let endpoint = AILocalEndpoint(address: dir.path + "/ai-cli.sock")
    #endif
    defer { try? FileManager.default.removeItem(at: dir) }
    do {
        var options = AIIPCHost.Options()
        options.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let first = try AIIPCHost(endpoint: endpoint, options: options)
        try first.start()
        defer { first.stop() }
        let other = try AIIPCHost(endpoint: endpoint, options: options)
        defer { other.stop() }
        check((try? other.start()) == nil, "第二宿主不能占用端点")
        let token = try AITokenFile.read(atPath: dir.appendingPathComponent("ai-cli.token").path, expectedBytes: first.token.count)
        check(token == first.token, "绑定失败不得替换在用令牌")
        #if !os(Windows)
        let second = AILocalEndpoint(address: dir.path + "/second.sock")
        let old = try AILocalListener(endpoint: second)
        old.stop()
        let current = try AILocalListener(endpoint: second)
        defer { current.stop() }
        old.stop()
        check(FileManager.default.fileExists(atPath: second.address), "旧监听器重复停止不得移除新监听器")
        #endif
    } catch { check(false, "端点隔离 \(error)") }
}

private func p3Context(_ gate: SafetyGate.State) -> AIDesktopContext {
    AIDesktopContext(safety: gate, configuredHost: p3Host, peer: p3Host, occupied: false, monitored: true,
                     robotCode: true, robotEnabled: gate.currentlyEnabled, mode: .teleoperated)
}

private func phase3PendingSafety() {
    // 同一次会话拥有使能租约，还有另一条输入指令正在等待审批。
    for action in ["estop", "remote", "link", "watchdog", "global", "timeout", "tighten", "pause", "cutoff"] {
        let clock = AIManualClock()
        let control = AIDesktopControl(clock: clock)
        var gate = SafetyGate.State(commConnected: true)
        do {
            let policy = try AIPolicyFile.decode(p3Ask).get()
            _ = try control.update(policy, context: p3Context(gate))
            check(control.attach("a", client: "fixture"), "模拟会话")
            func submit(_ method: String, _ params: AIJSON, waiting: String? = nil) throws -> AIDesktopEffect {
                try control.authorize(method, params: params, session: "a", waiting: waiting, context: p3Context(gate))
            }
            let args: AIJSON = ["duration": 3]
            guard case .wait(let enable) = try submit("enable", args) else { check(false, "使能须逐次批准"); return }
            try control.decide(id: enable, approve: true, context: p3Context(gate))
            guard case .enable = try submit("enable", args, waiting: enable) else { check(false, "使能失败"); return }
            gate.currentlyEnabled = true
            let input: AIJSON = ["axes":[1]]
            guard case .wait(let id) = try submit("input.set", input) else { check(false, "输入须逐次批准"); return }
            try control.decide(id: id, approve: true, context: p3Context(gate))
            _ = try submit("input.set", input, waiting: id)
            guard case .wait(let pending) = try submit("input.set", input) else { check(false, "第二次输入重新审批"); return }
            check(control.active && control.pending && !control.virtualInput.isNeutral, "租约、虚拟输入与审批同时存在")
            switch action {
            case "tighten": check(try control.update(.headlessReadOnly, context: p3Context(gate)), "收紧要求补帧")
            case "pause": control.invalidateControl("pause", pause: true)
            case "cutoff": control.cutOff()
            default:
                switch action {
                case "estop": gate.estopEngaged = true
                case "remote": gate.remoteEstopReported = true
                case "link": gate.commConnected = false
                case "watchdog": gate.watchdogHealthy = false
                case "global": gate.globalEstopReady = false
                default: clock.advance(by: policy.guardrails.leaseIntervalSeconds)
                }
                guard let reason = control.stopReason(p3Context(gate)) else { check(false, "有租约时触发 \(action)"); return }
                control.invalidateControl(reason, pause: true)
            }
            check(!control.active && !control.pending && control.virtualInput.isNeutral, "清空 \(action)")
            check((try? control.decide(id: pending, approve: true, context: p3Context(gate))) == nil, "无过期批准 \(action)")
        } catch { check(false, "\(action) \(error)") }
    }
}

private func phase3Boundaries() {
    // 审计时间可以随校时回拨，排他游标必须只认追加顺序。
    let dir = aiTempDirectory("audit-clock")
    defer { try? FileManager.default.removeItem(at: dir) }
    do {
        var seconds = 100.0
        let log = try AIAuditLog(directory: dir, clock: { Date(timeIntervalSince1970: seconds) })
        defer { log.close() }
        for n in 1...4 {
            seconds -= 1
            check(log.append(session: "one", action: "record.\(n)", decision: .event), "记录审计事件")
        }
        let page = try log.desktopPage(before: nil, limit: 2, export: false)
        check(page["records"].arrayValue?.map { $0["seq"] } == [4,3] && page["nextBefore"] == 3, "回拨后仍按序号倒序")
        let export = try log.desktopPage(before: page["nextBefore"].intValue, limit: 2, export: true)
        let records = try export["jsonl"].stringValue?.split(separator: "\n").map { try AIJSON.decode(String($0))["seq"] }
        check(records == [2,1] && export["nextBefore"].isNull, "跨页导出无重复、遗漏")
    } catch { check(false, "回拨分页 \(error)") }

    let b = CoreBridge()
    p3Ready(b)
    _ = b.configure(team: 0, manualIP: p3Host, protocolKind: 0)
    b.handleClientEvent(.commState(.connected(host: p3Host)))
    check(callAI(b, "policy_update", ["level":"readOnly"])["ok"] == true, "空闲只读")
    b.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(b.currentSnapshot.control.enabled, "人工使能后检查限幅")
    let raised: AIJSON = ["level":"readOnly","guardrails":["maxStickMagnitude":0.8]]
    check(callAI(b, "policy_update", raised)["ok"] == false, "运行时不能在只读档预存更高限幅")
    let snapshot = callAI(b, "snapshot")["data"]
    check(snapshot["policy"]["guardrails"]["maxStickMagnitude"].doubleValue == 0 && b.currentSnapshot.control.enabled,
          "拒绝修改时保持原限幅及手动控制")
    check(callAI(b, "policy_update", ["level":"off"])["ok"] == true && !b.currentSnapshot.control.enabled, "关闭始终失能")
}

private func phase3History() {
    let clock = AIManualClock()
    let control = AIDesktopControl(clock: clock)
    var gate = SafetyGate.State(commConnected: true)
    do {
        _ = try control.update(AIPolicyFile.decode(p3Sim).get(), context: p3Context(gate))
        _ = control.attach("history", client: "fixture")
        _ = try control.authorize("enable", params: ["duration": 3], session: "history", waiting: nil, context: p3Context(gate))
        gate.currentlyEnabled = true
        for n in 1...40 {
            _ = try control.authorize("input.set", params: ["axes": [.int(Int64(n))]], session: "history",
                                      waiting: nil, context: p3Context(gate))
        }
        let items = control.snapshot(p3Context(gate), listening: true)["inputHistory"].arrayValue ?? []
        check(items.count == 32 && items.first?["id"] == 9 && items.last?["id"] == 40, "覆盖最早记录且按时间排序")
        check(items.allSatisfy { $0["sent"].isNull }, "未出帧不记为下发")
        clock.advance(by: AIInputArbitrator.defaultInputTTL)
        check(control.virtualInput.isNeutral, "虚拟输入独立到时归零")
    } catch { check(false, "历史环 \(error)") }
}

private func phase3DisableBarrier() {
    let bridge = CoreBridge()
    p3Ready(bridge)
    _ = bridge.configure(team: 0, manualIP: p3Host, protocolKind: 0)
    bridge.handleClientEvent(.commState(.connected(host: p3Host)))
    _ = callAI(bridge, "policy_update", p3Sim)
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(bridge.currentSnapshot.control.enabled, "并发前置已使能")
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let returned = DispatchSemaphore(value: 0)
    bridge.setDisableSenderForTest { _ in
        entered.signal()
        _ = release.wait(timeout: .now() + 3)
    }
    DispatchQueue.global().async {
        _ = callAI(bridge, "policy_update", ["level":"readOnly"])
        returned.signal()
    }
    check(entered.wait(timeout: .now() + 2) == .success, "进入同步发送")
    check(returned.wait(timeout: .now()) == .timedOut, "补帧完成前宿主调用不返回")
    check(callAI(bridge, "policy_update", p3Sim)["ok"] == false, "补帧在途不能放权")
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(!bridge.currentSnapshot.control.enabled, "补帧在途不能再次置位")
    release.signal()
    check(returned.wait(timeout: .now() + 2) == .success, "补帧与桥锁无环")
    bridge.setDisableSenderForTest(nil)
    check(callAI(bridge, "policy_update", p3Sim)["ok"] == true, "完成后释放运行态锁")
}


// MARK: #516 审计写锁并发边缘：旧 cutoff/off 尾段不误关新监听句柄；启动失败与 !accepted 交还写锁

private final class Issue516OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

private final class Issue516ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AIJSON = .null
    func set(_ value: AIJSON) { lock.lock(); stored = value; lock.unlock() }
    func get() -> AIJSON { lock.lock(); defer { lock.unlock() }; return stored }
}

private func issue516WriterLockIsFree(in dir: URL) -> Bool {
    guard let probe = try? AIAuditLog(directory: dir) else { return false }
    let free = !probe.isReadOnly && probe.isWriteHealthy
    probe.close()
    return free
}

private func issue516WriterLockHeld(in dir: URL) -> Bool {
    guard let probe = try? AIAuditLog(directory: dir) else { return false }
    let held = probe.isReadOnly
    probe.close()
    return held
}

private func issue516MakeSubdir(in base: URL, name: String) -> URL? {
    let dir = base.appendingPathComponent(name, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    } catch {
        check(false, "#516 建子目录 \(name) 失败 \(error)")
        return nil
    }
}

private func issue516Endpoint(_ tag: String, base: URL) -> AILocalEndpoint {
    #if os(Windows)
    return AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-AI-516-\(tag)-\(UUID().uuidString)")
    #else
    return AILocalEndpoint(address: base.path + "/\(tag)-\(UUID().uuidString.prefix(8)).sock")
    #endif
}

private func aiIssue516AuditTailVsListen() {
    let fm = FileManager.default
    let base: URL
    #if os(Windows)
    base = aiTempDirectory("p3-audit-516-tail")
    #else
    guard let shortBase = aiShortTempDirectory("p516") else { check(false, "#516 没有临时目录"); return }
    base = shortBase
    #endif
    defer { try? fm.removeItem(at: base) }

    for isPolicyOff in [false, true] {
        let label = isPolicyOff ? "policy-off" : "cutoff"
        guard let dir = issue516MakeSubdir(in: base, name: label) else { continue }
        let ep = issue516Endpoint(isPolicyOff ? "po" : "co", base: base)
        let tokenPath = dir.appendingPathComponent("ai.token").path
        let config = AIDesktopConfiguration(endpoint: ep, tokenFile: tokenPath, auditDirectory: dir)
        let bridge = CoreBridge(client: DSClient(), ai: config)
        p3Ready(bridge)

        // 在 aiServer == nil 时预开可写审计句柄，使旧收尾的 closing == nil，专注验证句柄复用后的释放守卫
        let page = callAI(bridge, "audit_page", ["limit": 5])
        check(page["ok"] == true, "#516(\(label)): 预开审计日志成功")
        check(issue516WriterLockHeld(in: dir) && callAI(bridge, "snapshot")["data"]["listening"].boolValue == false,
              "#516(\(label)): 前置条件为持有审计写锁且无监听")

        let once = Issue516OnceFlag()
        let parked = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let resultBox = Issue516ResultBox()
        bridge.setAIAuditReleaseHookForTest {
            if once.take() {
                parked.signal()
                _ = proceed.wait(timeout: .now() + 10)
            }
        }

        let offOp = isPolicyOff ? "policy_update" : "cutoff"
        let offArgs: AIJSON = isPolicyOff ? ["level": "off"] : [:]
        DispatchQueue.global().async {
            resultBox.set(callAI(bridge, offOp, offArgs))
            done.signal()
        }

        guard parked.wait(timeout: .now() + 5) == .success else {
            check(false, "#516(\(label)): 旧 \(label) 尾段未按预期进入释放前钩子")
            proceed.signal()
            _ = done.wait(timeout: .now() + 5)
            bridge.setAIAuditReleaseHookForTest(nil)
            bridge.stop()
            continue
        }

        let simPolicy = callAI(bridge, "policy_update", p3Sim)
        let listen = callAI(bridge, "listen")
        bridge.setAIAuditReleaseHookForTest(nil)
        proceed.signal()
        let tailFinished = done.wait(timeout: .now() + 5) == .success
        let offResult = resultBox.get()

        check(simPolicy["ok"] == true && listen["ok"] == true && tailFinished && offResult["ok"] == true,
              "#516(\(label)): 旧收尾尾段交错新 policy_update(sim)+listen 均执行成功（sim=\(simPolicy), listen=\(listen), off=\(offResult)）")
        check(issue516WriterLockHeld(in: dir),
              "#516(\(label)): 旧 \(label) 尾段未误关新监听复用的审计句柄（目录写所有权仍由本宿主持有）")
        check(callAI(bridge, "snapshot")["data"]["listening"].boolValue == true,
              "#516(\(label)): 旧 \(label) 返回后新监听仍在监听")

        var opts = AIIPCClient.Options()
        opts.tokenFilePath = tokenPath
        opts.requestTimeoutMs = 2_000
        let ipc = AIIPCClient(endpoint: ep, options: opts)
        let connected = (try? ipc.connect()) != nil
        let statusReply: AIJSON? = connected ? (try? ipc.call("status")) : nil
        ipc.close()
        check(statusReply != nil, "#516(\(label)): 新监听后续 IPC status 请求成功（审计写入正常）")
        check(callAI(bridge, "snapshot")["data"]["listening"].boolValue == true,
              "#516(\(label)): 新监听后续审计写入后未被切断")

        let allRecords = (try? AIAuditLog(directory: dir).read(AIAuditLog.Query(newestFirst: false))) ?? []
        let listenSeq = allRecords.filter { $0.action == "desktop.listen" }.map(\.sequence).max() ?? 0
        check(listenSeq > 0 && allRecords.contains { $0.action == "status" && $0.sequence > listenSeq },
              "#516(\(label)): 审计落盘包含旧收尾之后新监听写入的记录")

        _ = callAI(bridge, "cutoff")
        check(issue516WriterLockIsFree(in: dir), "#516(\(label)): 测试收尾后审计写锁正常交还")
        bridge.stop()
    }
}

private func aiIssue516ListenStartFailureReleasesLock() {
    let fm = FileManager.default
    let base: URL
    #if os(Windows)
    base = aiTempDirectory("p3-audit-516-fail")
    #else
    guard let shortBase = aiShortTempDirectory("p516f") else { check(false, "#516 没有临时目录"); return }
    base = shortBase
    #endif
    defer { try? fm.removeItem(at: base) }

    // 1) server.start() 抛错：tokenFile 指向已存在的目录，三平台 AITokenFile.write 都必抛错，而审计写锁已新开且桌面 start 审计已落盘
    if let dir = issue516MakeSubdir(in: base, name: "start-fail") {
        let tokenDir = dir.appendingPathComponent("token-is-dir", isDirectory: true)
        do {
            try fm.createDirectory(at: tokenDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            check(false, "#516(start-fail): 建占位目录失败 \(error)")
        }
        let ep = issue516Endpoint("sf", base: base)
        let config = AIDesktopConfiguration(endpoint: ep, tokenFile: tokenDir.path, auditDirectory: dir)
        let bridge = CoreBridge(client: DSClient(), ai: config)
        p3Ready(bridge)
        check(callAI(bridge, "policy_update", p3Sim)["ok"] == true, "#516(start-fail): 前置策略就绪")
        let failedListen = callAI(bridge, "listen")
        check(failedListen["ok"] == false, "#516(start-fail): token 目标为目录时 listen 返回失败")
        let records = (try? AIAuditLog(directory: dir).read(AIAuditLog.Query(newestFirst: false))) ?? []
        check(records.contains { $0.action == "desktop.start" },
              "#516(start-fail): 失败发生在已新开写锁审计并执行 server.start 写入之后")
        check(callAI(bridge, "snapshot")["data"]["listening"].boolValue == false
              && issue516WriterLockIsFree(in: dir),
              "#516(start-fail): server.start 抛错后同步交还本次新打开的审计写锁")

        let nextDir = dir
        let nextEp = issue516Endpoint("sf-next", base: base)
        let nextToken = nextDir.appendingPathComponent("next.token").path
        let next = CoreBridge(client: DSClient(), ai: AIDesktopConfiguration(
            endpoint: nextEp, tokenFile: nextToken, auditDirectory: nextDir))
        p3Ready(next)
        let nextPolicy = callAI(next, "policy_update", p3Sim)
        let nextListen = callAI(next, "listen")
        check(nextPolicy["ok"] == true && nextListen["ok"] == true
              && callAI(next, "snapshot")["data"]["listening"].boolValue == true,
              "#516(start-fail): 同目录后继宿主立即取得写所有权并监听成功（\(nextListen)）")
        _ = callAI(next, "cutoff")
        next.stop()
        bridge.stop()
    }

    // 2) AIDesktopServer(...) 初始化抛错：endpoint 未过 validated()，同样在 auditLog(create: true) 之后抛错
    if let dir = issue516MakeSubdir(in: base, name: "init-fail") {
        #if os(Windows)
        let badEp = AILocalEndpoint(address: "not-a-pipe-endpoint")
        #else
        let badEp = AILocalEndpoint(address: "relative-endpoint.sock")
        #endif
        let config = AIDesktopConfiguration(endpoint: badEp,
                                            tokenFile: dir.appendingPathComponent("init.token").path,
                                            auditDirectory: dir)
        let bridge = CoreBridge(client: DSClient(), ai: config)
        p3Ready(bridge)
        check(callAI(bridge, "policy_update", p3Sim)["ok"] == true, "#516(init-fail): 前置策略就绪")
        let failedListen = callAI(bridge, "listen")
        check(failedListen["ok"] == false, "#516(init-fail): 非法 endpoint 时 listen 初始化失败")
        check(issue516WriterLockIsFree(in: dir),
              "#516(init-fail): AIDesktopServer 初始化抛错后同步交还本次新打开的审计写锁")

        let nextEp = issue516Endpoint("if-next", base: base)
        let next = CoreBridge(client: DSClient(), ai: AIDesktopConfiguration(
            endpoint: nextEp, tokenFile: dir.appendingPathComponent("next.token").path, auditDirectory: dir))
        p3Ready(next)
        _ = callAI(next, "policy_update", p3Sim)
        let nextListen = callAI(next, "listen")
        check(nextListen["ok"] == true && callAI(next, "snapshot")["data"]["listening"].boolValue == true,
              "#516(init-fail): 同目录后继宿主立即取得写所有权并监听成功（\(nextListen)）")
        _ = callAI(next, "cutoff")
        next.stop()
        bridge.stop()
    }
}

private func aiIssue516ListenPreemptedReleasesLock() {
    let fm = FileManager.default
    let base: URL
    #if os(Windows)
    base = aiTempDirectory("p3-audit-516-preempt")
    #else
    guard let shortBase = aiShortTempDirectory("p516p") else { check(false, "#516 没有临时目录"); return }
    base = shortBase
    #endif
    defer { try? fm.removeItem(at: base) }

    guard let dir = issue516MakeSubdir(in: base, name: "preempted") else { return }
    let ep = issue516Endpoint("pre", base: base)
    let tokenPath = dir.appendingPathComponent("ai.token").path
    let bridge = CoreBridge(client: DSClient(), ai: AIDesktopConfiguration(
        endpoint: ep, tokenFile: tokenPath, auditDirectory: dir))
    p3Ready(bridge)
    defer { bridge.stop() }

    check(callAI(bridge, "policy_update", p3Sim)["ok"] == true && issue516WriterLockIsFree(in: dir),
          "#516(!accepted): 前置策略为 simOnly 且尚未持有审计写锁")

    let once = Issue516OnceFlag()
    let parked = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    let resultBox = Issue516ResultBox()
    bridge.setAIAuditListenStartHookForTest {
        if once.take() {
            parked.signal()
            _ = proceed.wait(timeout: .now() + 10)
        }
    }

    DispatchQueue.global().async {
        resultBox.set(callAI(bridge, "listen"))
        done.signal()
    }

    guard parked.wait(timeout: .now() + 5) == .success else {
        check(false, "#516(!accepted): listen 未按预期进入启动前钩子")
        proceed.signal()
        _ = done.wait(timeout: .now() + 5)
        bridge.setAIAuditListenStartHookForTest(nil)
        return
    }

    // listen 已捕获旧 aiEpoch 并置 aiStarting = true；此处 cutoff 推进 aiEpoch 并切 Off 后，listen 才打开新写锁
    let cutoffResult = callAI(bridge, "cutoff")
    bridge.setAIAuditListenStartHookForTest(nil)
    proceed.signal()
    let listenFinished = done.wait(timeout: .now() + 10) == .success
    let listenResult = resultBox.get()

    check(cutoffResult["ok"] == true && listenFinished && listenResult["ok"] == false,
          "#516(!accepted): 并发 cutoff 推进 epoch 后 listen 返回不可用（cutoff=\(cutoffResult), listen=\(listenResult)）")
    let records = (try? AIAuditLog(directory: dir).read(AIAuditLog.Query(newestFirst: false))) ?? []
    check(records.contains { $0.action == "desktop.start" },
          "#516(!accepted): listen 实际完成了 server.start 审计写入（确认走 !accepted 而非启动抛错）")
    check(issue516WriterLockIsFree(in: dir),
          "#516(!accepted): 被抢占的 !accepted 路径同步交还本次新打开的审计写锁")

    let nextEp = issue516Endpoint("pre-next", base: base)
    let next = CoreBridge(client: DSClient(), ai: AIDesktopConfiguration(
        endpoint: nextEp, tokenFile: dir.appendingPathComponent("next.token").path, auditDirectory: dir))
    p3Ready(next)
    let nextPolicy = callAI(next, "policy_update", p3Sim)
    let nextListen = callAI(next, "listen")
    check(nextPolicy["ok"] == true && nextListen["ok"] == true
          && callAI(next, "snapshot")["data"]["listening"].boolValue == true,
          "#516(!accepted): 同目录后继宿主立即取得写所有权并监听成功（\(nextListen)）")
    _ = callAI(next, "cutoff")
    next.stop()
}
