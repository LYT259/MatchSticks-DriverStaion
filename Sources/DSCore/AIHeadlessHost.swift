import Foundation

// MARK: - 无头宿主（AI CLI Phase 2，ADR-0023）
//
// 没有桌面宿主时，CLI 用 sim start 拉起的一个轻量守护会话：同一套 IPC 协议的另一个宿主。
// - 权限在内核里钳到 Sim-Only（AIHeadlessCeiling），永不对真机开放；
// - 独立端点（套接字 ai-cli-headless.sock / 管道名加 -Headless），不占桌面宿主的端点；
// - 被控对象是本机回环仿真器：进程内的 AISimRobot，或拉起来的 MatchSticksDriverStaionSim；
// - 每条请求都写审计；审计故障时拒绝新控制，但 disable / practice.stop / input.clear / sim.stop 始终可执行；
// - 空闲到点自己退出：没有会话，并且仿真器已经停了、或者权限已经空闲撤权。

/// 一次 sim.start 的请求，解析并校验过。
public struct AISimulatorRequest: Sendable, Equatable {
    public var plant: AISimPlantKind = .pid
    public var seed: UInt64 = 1
    /// auto：有外部仿真器就用它，没有用进程内的；external / embedded：点名要哪一种
    public var simulator = "auto"
    /// 非 nil：不拉仿真器，挂到一个已经在跑的回环仿真器上
    public var attach: AIControlEndpoint?

    public init() {}

    public static func parse(_ params: AIJSON) throws -> AISimulatorRequest {
        var request = AISimulatorRequest()
        if case .null = params["plant"] {
        } else if let text = params["plant"].stringValue, let plant = AISimPlantKind(rawValue: text) {
            request.plant = plant
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_plant")
        }
        if case .null = params["seed"] {
        } else if let seed = params["seed"].intValue, (0...9_007_199_254_740_991).contains(seed) {
            request.seed = UInt64(seed)
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_seed")
        }
        if case .null = params["simulator"] {
        } else if let text = params["simulator"].stringValue, ["auto", "external", "embedded"].contains(text) {
            request.simulator = text
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_simulator")
        }
        if case .null = params["host"] { return request }
        // 指名挂到一个端点：先看主机是不是字面量回环，再谈端口。非回环一律 DENIED_BY_POLICY，先于其他检查
        guard let host = params["host"].stringValue, !host.isEmpty else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_host")
        }
        // 控制环只拨数字地址：回环主机名一律落成字面量 127.0.0.1，别的名字按非回环拒
        guard AIPolicy.isLoopbackHost(host) else {
            throw AIControlPlane.loopbackDefect(AIControlEndpoint(host: host, controlPort: 1, ntPort: 1))
                ?? AIDenial(code: .deniedByPolicy, reason: "non_loopback_target")
        }
        // 控制环只会拨 127.0.0.1：localhost 是它的别名。其余回环写法（::1、127.0.0.2）不悄悄换成别的地址，
        // 指名了哪个端点就连哪个；连不了就明说不支持
        let lowered = host.lowercased()
        guard lowered == AIControlPlane.loopbackHost || lowered == "localhost" else {
            throw AIDenial(code: .invalidArgument, reason: "unsupported_loopback_host")
        }
        let literal = AIControlPlane.loopbackHost
        guard let controlPort = params["controlPort"].intValue, (1...65_535).contains(controlPort) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_port")
        }
        guard let ntPort = params["ntPort"].intValue, (1...65_535).contains(ntPort) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_nt_port")
        }
        var tcpPort: UInt16 = 0
        if case .null = params["tcpPort"] {
        } else if let value = params["tcpPort"].intValue, (0...65_535).contains(value) {
            tcpPort = UInt16(value)
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_tcp_port")
        }
        request.attach = AIControlEndpoint(host: literal, controlPort: UInt16(controlPort), ntPort: UInt16(ntPort), tcpPort: tcpPort)
        return request
    }

    /// 规范化之后的请求：幂等判断比的是它。
    public var json: AIJSON {
        var object: [String: AIJSON] = [
            "plant": .string(plant.rawValue),
            "seed": .int(Int64(seed)),
            "simulator": .string(simulator),
        ]
        object["attach"] = attach.map { $0.json } ?? .null
        return .object(object)
    }
}

public final class AIHeadlessHost: AIIPCControlBackend, AIIPCDataSource, @unchecked Sendable {
    public struct Options {
        /// IPC 端点；nil = 默认无头端点（与桌面端点同一个目录）
        public var endpoint: AILocalEndpoint?
        public var tokenFilePath: String?
        /// 人工策略文件；nil = 默认位置
        public var policyFilePath: String?
        /// 审计目录；nil = 令牌目录下的 ai-headless-audit
        public var auditDirectory: String?
        /// 外部仿真器可执行文件。nil = 与本可执行文件同目录的 MatchSticksDriverStaionSim；空串 = 不用外部仿真器
        public var externalSimulatorPath: String?
        /// 没有会话、并且（仿真器没在跑 或 权限已空闲撤权）满这么久，守护进程自己退出
        public var idleExitSeconds: TimeInterval = 60
        /// 控制面的 20ms 节拍；测试关掉
        public var startClock = true
        public var clock: any AIMonotonicClock = AISystemMonotonicClock()
        public var environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
        public init() {}
    }

    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case invalidEndpoint(AILocalEndpoint.Defect)
        case listener(AILocalListener.Failure)
        case host(AIIPCHost.Failure)
        case alreadyRunning
        case notRunning

        public var description: String {
            switch self {
            case .invalidEndpoint(let defect): return defect.description
            case .listener(let failure): return failure.description
            case .host(let failure): return failure.description
            case .alreadyRunning: return "无头宿主已经在运行"
            case .notRunning: return "无头宿主没有在运行"
            }
        }
    }

    /// 守护进程主循环为什么返回。
    public enum ExitReason: String, Sendable {
        /// 收到停机请求（信号）
        case requested
        /// 空闲到点
        case idle
        /// 宿主已经被停掉
        case stopped
    }

    public static let auditDirectoryName = "ai-headless-audit"
    /// 等外部仿真器把 NT4 端点准备好的上限
    static let simulatorAttachBudget: TimeInterval = 3
    /// 等控制环跟仿真器握上手的上限
    static let simulatorLinkBudget: TimeInterval = 2

    public let options: Options
    public let endpoint: AILocalEndpoint
    public let tokenFilePath: String
    /// 策略文件的读数结果（初始策略、来源、不可用时的原因）
    public let policySource: AIPolicyFile.Loaded
    public let auditDirectory: URL
    public let audit: AIAuditLog?
    public let plane: AIControlPlane
    private let policy: AIPolicyAuthority
    private let leaseGuard: AILeaseGuard
    private let gate: AIPolicyGate
    private let lock = NSLock()
    private let simulatorTransitionLock = NSLock()
    private var host: AIIPCHost?
    private var external: AIHeadlessProcess.Child?
    private var simulatorMode = ""
    private var simulatorNote: String?
    /// 最近一次 sim.start 的规范化请求
    private var simulatorRequest: AISimulatorRequest?
    private var running = false
    private let logRootValue: URL?

    /// 读策略文件、打开审计、备好控制面。端点要等 start() 才绑。
    public init(options: Options = Options()) throws {
        self.options = options
        endpoint = options.endpoint ?? .headless(environment: options.environment)
        do {
            try endpoint.validated()
        } catch let defect as AILocalEndpoint.Defect {
            throw Failure.invalidEndpoint(defect)
        }
        tokenFilePath = options.tokenFilePath ?? endpoint.headlessTokenFilePath(environment: options.environment)
        policySource = AIPolicyFile.load(path: options.policyFilePath
            ?? AIPolicyFile.defaultPath(environment: options.environment))
        policy = AIPolicyAuthority(policy: policySource.policy)
        leaseGuard = AILeaseGuard(policy: policySource.policy, clock: options.clock)
        if let directory = options.auditDirectory {
            auditDirectory = URL(fileURLWithPath: directory, isDirectory: true)
        } else {
            auditDirectory = URL(fileURLWithPath: (tokenFilePath as NSString).deletingLastPathComponent, isDirectory: true)
                .appendingPathComponent(Self.auditDirectoryName, isDirectory: true)
        }
        // 审计落不了盘不阻止宿主起来（还能读），但控制一律拒绝，见 requireAudit。
        // Windows 上不传权限属性，与建令牌目录时同一个写法：那边不靠目录的权限位
        let auditDirectoryCreated: Bool
        #if os(Windows)
        auditDirectoryCreated = (try? FileManager.default.createDirectory(at: auditDirectory,
                                                                          withIntermediateDirectories: true)) != nil
        #else
        auditDirectoryCreated = (try? FileManager.default.createDirectory(at: auditDirectory,
                                                                           withIntermediateDirectories: true,
                                                                           attributes: [.posixPermissions: 0o700])) != nil
        #endif
        var opened: AIAuditLog?
        if auditDirectoryCreated { opened = try? AIAuditLog(directory: auditDirectory) }
        audit = opened
        var planeOptions = AIControlPlane.Options()
        planeOptions.startClock = options.startClock
        plane = AIControlPlane(policy: policy, leaseGuard: leaseGuard, audit: audit, options: planeOptions)
        gate = AIPolicyGate(policy: policy, leaseGuard: leaseGuard)
        logRootValue = AILogExport.defaultLogRoot(environment: options.environment)
    }

    deinit {
        stop()
    }

    // MARK: 生命周期

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public var activeSessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return host?.activeSessionCount ?? 0
    }

    /// 写令牌文件、绑端点、开始接受连接。
    public func start() throws {
        lock.lock()
        if running {
            lock.unlock()
            throw Failure.alreadyRunning
        }
        running = true
        lock.unlock()
        #if !os(Windows)
        do {
            try AILocalListener.prepareDirectory(endpoint.directory)
        } catch let failure as AILocalListener.Failure {
            markStopped()
            throw Failure.listener(failure)
        }
        #endif
        var hostOptions = AIIPCHost.Options()
        hostOptions.tokenFilePath = tokenFilePath
        let created: AIIPCHost
        do {
            created = try AIIPCHost(endpoint: endpoint, policy: policy, leaseGuard: leaseGuard, auditLog: audit,
                                    source: self, control: self, options: hostOptions)
            try created.start()
        } catch let failure as AIIPCHost.Failure {
            markStopped()
            throw Failure.host(failure)
        } catch {
            markStopped()
            throw Failure.host(.tokenFile("\(error)"))
        }
        lock.lock()
        host = created
        lock.unlock()
    }

    private func markStopped() {
        lock.lock()
        running = false
        lock.unlock()
    }

    /// 先失能归零、收掉仿真器，再摘端点。
    public func stop() {
        simulatorTransitionLock.lock()
        defer { simulatorTransitionLock.unlock() }
        lock.lock()
        let wasRunning = running
        running = false
        let current = host
        host = nil
        let child = external
        external = nil
        simulatorRequest = nil
        lock.unlock()
        guard wasRunning else { return }
        plane.detach()
        child?.terminate()
        current?.stop()
        audit?.close()
        // 令牌只清自己写的那一个普通文件
        let token = URL(fileURLWithPath: tokenFilePath)
        if AISafePath.isRegularFile(token), !AISafePath.isSymbolicLink(token) {
            try? FileManager.default.removeItem(at: token)
        }
    }

    /// 守护进程的主循环：等到空闲退出或外部要求停止（信号）。宿主没在运行时立刻返回。
    public func runUntilExit(shouldExit: () -> Bool = { AIStopFlag.isRaised }) -> ExitReason {
        let limit = max(1, options.idleExitSeconds)
        var idleSince: TimeInterval?
        while true {
            if !isRunning { return .stopped }
            reapFallenSimulator()
            if shouldExit() { return .requested }
            let eligible = activeSessionCount == 0 && (!plane.isAttached || leaseGuard.summary().idleDowngraded)
            let now = AIControlPlane.monotonic()
            if eligible {
                if idleSince == nil { idleSince = now }
                if now - (idleSince ?? now) >= limit { return .idle }
            } else {
                idleSince = nil
            }
            // 分片睡：停机信号最多 50ms 后被看到
            var sleptMs = 0
            while sleptMs < 250, !shouldExit() {
                Thread.sleep(forTimeInterval: 0.05)
                sleptMs += 50
            }
        }
    }

    private func currentSimulatorPlant() -> AISimPlantKind? {
        lock.lock()
        defer { lock.unlock() }
        return simulatorRequest?.plant
    }

    private func currentHost() -> AIIPCHost? {
        lock.lock()
        defer { lock.unlock() }
        return host
    }

    /// 外部仿真器自己退了（崩溃、被人关掉）：链路已经断在那边，这边把目标摘干净。
    private func reapFallenSimulator() {
        simulatorTransitionLock.lock()
        defer { simulatorTransitionLock.unlock() }
        lock.lock()
        let fallen = external.map { !$0.isRunning } ?? false
        if fallen {
            external = nil
            simulatorRequest = nil
        }
        lock.unlock()
        if fallen { plane.detach() }
    }

    // MARK: AIIPCControlBackend

    public var controlCeiling: AIPermissionLevel { AIHeadlessCeiling.maximumLevel }

    public var controlSchema: AIJSON { AIIPC.controlSchema }

    public func handleControl(_ method: String, params: AIJSON, session: String) throws -> AIJSON {
        do {
            return try adjudicateControl(method, params: params, session: session)
        } catch let denial as AIDenial {
            throw denial.withMissingInData
        }
    }

    private func adjudicateControl(_ method: String, params: AIJSON, session: String) throws -> AIJSON {
        let auditExempt = ["disable", "practice.stop", "input.clear", "sim.stop"]
        if !auditExempt.contains(method) { try requireAudit() }
        switch method {
        case "sim.start":
            return try startSimulator(params)
        case "sim.stop":
            return stopSimulator()
        default:
            guard plane.isAttached else {
                throw AIDenial(code: .notConnected, reason: "target_not_attached", data: ["hint": .string("run sim start first")])
            }
            let result = try plane.handle(method, params: params, session: session)
            // 以状态作答的方法统一包在 status 里，与方法表写的一致
            let statusShaped = ["mode.set", "enable", "lease.renew", "input.set", "input.clear", "practice.start"]
            return statusShaped.contains(method) ? ["status": result] : result
        }
    }

    public func startControlStream(_ method: String, params: AIJSON, session: String) throws -> AIIPCControlStream {
        guard method == "run.step" else { throw AIDenial(code: .methodNotFound, reason: "unknown_method") }
        try requireAudit()
        guard plane.isAttached else {
            throw AIDenial(code: .notConnected, reason: "target_not_attached", data: ["hint": .string("run sim start first")])
        }
        // 没点名采样主题就采这个被控对象的全部主题（遥测列不占名额）
        var chosen = params
        // 进程内仿真器的被控对象从控制面读；外部仿真器的取 sim.start 时点名的那一个
        if case .null = params["topics"], let plant = plane.plantKind ?? currentSimulatorPlant() {
            var object = params.objectValue ?? [:]
            object["topics"] = .array(AISimTopics.all(for: plant).map(AIJSON.string))
            chosen = .object(object)
        }
        // 校验在占试验位之前：不合法的请求算没有开始过
        let request: AIRunStepRequest
        do {
            // 先判策略、再判时长上限：只读档位下上限是 0，不先判策略的话拒绝会去说时长
            try plane.checkRunStepPolicy(chosen)
            request = try AIRunStepRequest.parse(chosen,
                                                 maximumDuration: gate.effectivePolicy.guardrails.maxEnableDurationSeconds)
        } catch let denial as AIDenial {
            throw denial.withMissingInData
        }
        let engine = AIRunStepEngine(plane: plane, session: session, request: request)
        try engine.launch()
        return engine
    }

    public func sessionEnded(_ session: String) {
        plane.sessionEnded(session)
    }

    /// 审计写盘失败时立即失能；停机与清理命令由调用方继续放行。
    public func auditWriteFailed() {
        plane.auditWriteFailed()
    }

    /// 新控制要求审计对象存在且运行期写盘健康；失败时先失能再拒绝。
    private func requireAudit() throws {
        guard let audit, audit.isWriteHealthy else {
            plane.auditWriteFailed()
            throw AIDenial(code: .unavailable, reason: "audit_log_unavailable",
                           data: ["directory": .string(auditDirectory.path),
                                  "readOnly": .bool(audit?.isReadOnly ?? false),
                                  "writeFailure": audit?.lastWriteFailure.map { .string($0.description) } ?? .null])
        }
    }

    // MARK: 仿真器

    private var robotConnected: Bool {
        plane.statusJSON["robot"]["connected"].boolValue == true
    }

    private func simulatorInfoLocked() -> AIJSON {
        var object: [String: AIJSON] = ["mode": .string(simulatorMode)]
        if let simulatorRequest {
            object["plant"] = .string(simulatorRequest.plant.rawValue)
            object["seed"] = .int(Int64(simulatorRequest.seed))
        }
        object["endpoint"] = plane.attachedEndpoint?.json ?? .null
        object["note"] = simulatorNote.map(AIJSON.string) ?? .null
        return .object(object)
    }

    private func startSimulator(_ params: AIJSON) throws -> AIJSON {
        simulatorTransitionLock.lock()
        defer { simulatorTransitionLock.unlock() }
        // 档位是 Off 时连读都不给，起仿真器也没有意义
        if let denial = gate.adjudicate(.read(.status)) { throw denial }
        let request = try AISimulatorRequest.parse(params)
        lock.lock()
        let attached = plane.isAttached
        let current = simulatorRequest
        let running = simulatorInfoLocked()
        lock.unlock()
        if attached {
            // 同一份请求再发一次：返回在跑的那个，不重启
            if let current, current == request {
                return ["simulator": running, "alreadyRunning": true, "connected": .bool(robotConnected),
                        "status": plane.statusJSON]
            }
            throw AIDenial(code: .exceededLimit, reason: "simulator_already_running",
                          data: ["running": current?.json ?? [:], "hint": .string("run sim stop first")])
        }

        var robot: AISimRobot?
        var child: AIHeadlessProcess.Child?
        var mode = ""
        var note: String?
        let target: AIControlEndpoint
        if let attachTarget = request.attach {
            target = attachTarget
            mode = "attached"
        } else {
            let path = options.externalSimulatorPath ?? AIHeadlessProcess.siblingSimulatorPath()
            let wantsExternal = request.simulator != "embedded" && !(path?.isEmpty ?? true)
            if wantsExternal, let path, let ports = AIHeadlessProcess.freeLoopbackPorts() {
                let spawned = AIHeadlessProcess.Child()
                target = AIControlEndpoint(host: AIControlPlane.loopbackHost, controlPort: ports.control,
                                           ntPort: ports.nt4, tcpPort: ports.tcp)
                if let failure = spawned.launch(executable: path, arguments: [
                    "--udp-port", String(ports.control), "--tcp-port", String(ports.tcp),
                    "--camera-port", "0", "--radio-port", "0",
                    "--nt-port", String(ports.nt4), "--plant", request.plant.rawValue, "--seed", String(request.seed),
                    "--stdout-interval", "0", "--quiet",
                ], environment: ProcessInfo.processInfo.environment) {
                    // 环境原样继承，与拉起守护进程时一致：清空了它，Windows 上子进程起不了 Winsock
                    spawned.terminate()
                    throw AIDenial(code: .unavailable, reason: "simulator_start_failed", data: ["cause": .string(failure)])
                }
                child = spawned
                mode = "external"
            } else {
                // 没有外部仿真器（或点名要进程内的）：用内核自带的回环仿真机器人，三个平台同一份
                if request.simulator == "external" { note = "external_simulator_not_found" }
                var robotOptions = AISimRobot.Options()
                robotOptions.plant = request.plant
                robotOptions.seed = request.seed
                robotOptions.startClock = options.startClock
                let created = AISimRobot(options: robotOptions)
                do {
                    try created.start()
                } catch {
                    throw AIDenial(code: .unavailable, reason: "simulator_start_failed", data: ["cause": .string("\(error)")])
                }
                guard let bound = created.endpoint else {
                    created.stop()
                    throw AIDenial(code: .unavailable, reason: "simulator_start_failed")
                }
                robot = created
                target = AIControlEndpoint(host: bound.host, controlPort: bound.controlPort, ntPort: bound.ntPort)
                mode = "embedded"
            }
        }

        // 外部仿真器的 NT4 端点要等它自己起来：挂不上就重试到预算用完。目标不合格这类错重试也没有用
        var failure: Error?
        let deadline = DispatchTime.now() + .milliseconds(Int(Self.simulatorAttachBudget * 1000))
        while true {
            do {
                try plane.attach(to: target, simulator: robot, mode: mode)
                failure = nil
                break
            } catch let denial as AIDenial {
                failure = denial
                if [.deniedByPolicy, .exceededLimit, .invalidArgument].contains(denial.code) { break }
            } catch {
                failure = error
            }
            if DispatchTime.now() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if let failure {
            // 挂不上就不留任何东西：仿真器停掉，控制面保持没挂目标
            robot?.stop()
            child?.terminate()
            throw (failure as? AIDenial) ?? AIDenial(code: .notConnected, reason: "simulator_did_not_start")
        }
        // 宿主的只读 NT4 方法从现在起读这个仿真器
        currentHost()?.attachNT4(plane.nt4Client)
        lock.lock()
        external = child
        simulatorRequest = request
        simulatorMode = mode
        simulatorNote = note
        lock.unlock()
        // 等控制环跟仿真器握上手；没连上也不算失败，状态里如实报 connected
        let linkDeadline = DispatchTime.now() + .milliseconds(Int(Self.simulatorLinkBudget * 1000))
        while !robotConnected, DispatchTime.now() < linkDeadline { Thread.sleep(forTimeInterval: 0.02) }
        lock.lock()
        let info = simulatorInfoLocked()
        lock.unlock()
        return [
            "simulator": info,
            "alreadyRunning": false,
            "connected": .bool(robotConnected),
            "status": plane.statusJSON,
        ]
    }

    private func stopSimulator() -> AIJSON {
        simulatorTransitionLock.lock()
        defer { simulatorTransitionLock.unlock() }
        lock.lock()
        let attached = plane.isAttached
        let child = external
        external = nil
        simulatorRequest = nil
        simulatorMode = ""
        simulatorNote = nil
        lock.unlock()
        // 控制面先失能归零再断链；仿真器随后收掉
        plane.detach()
        child?.terminate()
        currentHost()?.attachNT4(nil)
        return ["stopped": .bool(attached)]
    }

    // MARK: AIIPCDataSource

    public func statusSnapshot() -> AIJSON {
        plane.poll()
        var snapshot = plane.statusJSON.objectValue ?? [:]
        snapshot["host"] = "headless"
        snapshot["ceiling"] = .string(AIHeadlessCeiling.name(for: controlCeiling))
        snapshot["policySource"] = policySource.json
        return .object(snapshot)
    }

    public func consoleTail(lines: Int) -> [AIJSON] {
        plane.consoleTail(lines: lines)
    }

    /// 日志目录与本机 CLI 无宿主时读的是同一个：经无头宿主导出与本地读结果一致
    public var logRoot: URL? { logRootValue }
}
