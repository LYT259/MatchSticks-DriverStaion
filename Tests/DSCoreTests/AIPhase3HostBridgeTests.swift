import Foundation
import DSCore
import DSCoreFFI

func runAIPhase3HostBridgeTests() {
    runTest("aiPhase3Endpoint", phase3Endpoint)
    runTest("aiPhase3Approval", phase3Approval)
    runTest("aiPhase3Host", phase3Host)
    runTest("aiPhase3PendingSafety", phase3PendingSafety)
    runTest("aiPhase3History", phase3History)
    runTest("aiPhase3Boundaries", phase3Boundaries)
    runTest("aiPhase3DisableBarrier", phase3DisableBarrier)
    runTest("aiPhase3Path", phase3Path)
    runTest("aiPhase3ApprovalIPC", phase3ApprovalIPC)
    runTest("aiPhase3Loopback", phase3Loopback)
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

private struct Phase3Files: AICLIFileSystem {
    let binary: Bool
    let shadowed: Bool
    func available(_ executable: URL) -> Bool { binary }
    func occupied(_ url: URL) -> Bool { shadowed }
    func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool { action != .uninstall }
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

private func p3Fixture(_ policy: AIJSON, body: (CoreBridge, AIIPCClient, AISimRobot) throws -> Void) {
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
        p3Ready(b)
        _ = b.configure(team: 0, manualIP: p3Host, protocolKind: 0)
        b.start()
        defer { b.stop() }
        guard p3Wait(b, { (try? AIJSON.decode(b.pollJSON()))?["robot"]["hasRobotCode"] == true }) else {
            check(false, "本机仿真未就绪"); return
        }
        check(callAI(b,"policy_update",policy)["ok"] == true, "开启仿真策略")
        let listen = callAI(b,"listen")
        guard listen["ok"] == true else { check(false, "IPC 启动失败 \(listen)"); return }
        var config = AIIPCClient.Options()
        config.tokenFilePath = token
        let ipc = AIIPCClient(endpoint: socket, options: config)
        try ipc.connect()
        defer { ipc.close() }
        try body(b, ipc, robot)
    } catch { check(false, "IPC 夹具 \(error)") }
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
            _ = try ipc.call("enable",params:["duration":3])
            _ = try ipc.call("input.set",params:["axes":[1],"buttons":1])
            check(b.currentSnapshot.control.enabled, "\(name) 前置")
            stop(b,ipc)
            p3AssertStopped(b)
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
