import Foundation

/// 每次裁决都由桌面宿主在取最终控制快照的同一把锁内现场构造，不从 IPC 解码。
public struct AIDesktopContext {
    public let safety: SafetyGate.State
    public let configuredHost: String?
    public let peer: String?
    public let occupied: Bool
    public let monitored: Bool
    public let robotCode: Bool
    public let robotEnabled: Bool
    public let mode: NIMode

    public init(safety: SafetyGate.State, configuredHost: String?, peer: String?, occupied: Bool,
                monitored: Bool, robotCode: Bool, robotEnabled: Bool, mode: NIMode) {
        self.safety = safety
        self.configuredHost = configuredHost
        self.peer = peer
        self.occupied = occupied
        self.monitored = monitored
        self.robotCode = robotCode
        self.robotEnabled = robotEnabled
        self.mode = mode
    }

    var target: AIPolicyTarget? {
        guard let host = configuredHost, host == AIControlPlane.loopbackHost, peer == host else { return nil }
        let target = AIPolicyTarget.verify(configuredHost: host, resolvedAddresses: [host], peerAddress: peer)
        return target.verifiedLoopback ? target : nil
    }

    public var blocked: String? {
        if !monitored { return "lifecycle_unavailable" }
        if case .deny = SafetyGate.evaluateEnable(safety) { return AILeaseGuard.safetyGateReason(safety) ?? "safety_gate" }
        if target == nil { return "non_loopback_target" }
        if !robotCode { return "robot_code_missing" }
        if occupied { return "control_occupied" }
        return nil
    }
}

public enum AIDesktopEffect {
    case wait(String)
    case enable(NIMode)
    case mode(NIMode)
    case disable(AIJSON)
    case write(AIDesktopWrite)
    case updated
}

public struct AIDesktopWrite: Sendable {
    public let topic: String
    public let value: NT4Client.Value
    public let policy: AIPolicy
    let generation: UInt64
    let session: String
}

private struct AIHistory {
    private var buffer: [AIJSON] = []
    private var next = 0
    mutating func push(_ item: AIJSON) {
        if buffer.count < 32 { buffer.append(item) } else { buffer[next] = item }
        next = (next + 1) % 32
    }
    var json: AIJSON { .array(Array(buffer[next...]) + buffer[..<next]) }
    mutating func recordTransmission(_ id: Int64, _ value: AIJSON) {
        guard let index = buffer.firstIndex(where: { $0["id"].intValue == id }),
              var fields = buffer[index].objectValue else { return }
        fields["sent"] = value
        buffer[index] = .object(fields)
    }
}

/// 单一写入者。宿主锁 → 审批 / 租约 / 仲裁，传输和文件操作均在宿主锁外。
/// 不声明 Sendable，SwiftUI 宿主也须按此约束持有。
public final class AIDesktopControl {
    let policy = AIPolicyAuthority()
    let leases: AILeaseGuard
    private let gate: AIPolicyGate
    private let approvals: AIApprovalQueue
    private let input: AIInputArbitrator
    private var inputs = AIHistory()
    private var inputSequence: Int64 = 0
    public private(set) var awaitingFrame: [Int: Int64] = [:]
    private var writes = AIHistory()
    private var clients: [String: AIJSON] = [:]
    private var generation: UInt64 = 0
    private var writing: String?
    private var lastCommand: String?
    private var ownerLeaseID: Int64?
    private var lastEnd: AIJSON = .null
    public private(set) var owner: String?
    public private(set) var paused = false
    public private(set) var physical = false
    public private(set) var lastStop: String?
    public var level: AIPermissionLevel { policy.current.level }
    public var pending: Bool { approvals.hasRequests }
    public var sessionCount: Int { clients.count }
    public var active: Bool { owner != nil || writing != nil }
    public var engaged: Bool { active || pending }
    public var virtualInput: AIVirtualInputState { owner == nil ? .neutral : input.current() }

    public init(clock: any AIMonotonicClock = AISystemMonotonicClock()) {
        let guardState = AILeaseGuard(clock: clock)
        leases = guardState
        let gate = AIPolicyGate(policy: policy, leaseGuard: guardState)
        self.gate = gate
        approvals = AIApprovalQueue(clock: clock)
        let host = AIControlPlane.loopbackHost
        let target = AIPolicyTarget.verify(configuredHost: host, resolvedAddresses: [host], peerAddress: host)
        input = AIInputArbitrator(policy: { gate.effectivePolicy }, target: { target }, clock: clock)
    }

    public func attach(_ session: String, client: String) -> Bool {
        guard level != .off, session != "0", clients[session] == nil, clients.count < 4 else { return false }
        clients[session] = ["id": .string(session), "client": AIUntrustedData(client, source: .logMetadata, maximumBytes: 64).json]
        return true
    }

    /// 返回 true 表示宿主还要落下最终使能位并冲刷失能帧。
    public func detach(_ session: String) -> Bool {
        clients[session] = nil
        approvals.invalidate(session: session)
        return owner == session || writing == session
    }

    public func invalidateControl(_ reason: String, pause: Bool = false) {
        generation &+= 1
        if let ownerLeaseID {
            lastEnd = ["leaseId": .int(ownerLeaseID), "reason": .string(reason)]
        }
        ownerLeaseID = nil
        owner = nil
        writing = nil
        approvals.invalidateAll()
        input.clear()
        awaitingFrame.removeAll()
        leases.revokeLease()
        if pause && level != .off { paused = true }
        lastStop = reason
    }

    public func cutOff() {
        invalidateControl("cutoff")
        clients.removeAll()
        _ = policy.humanUpdate(to: .default, controlActive: false)
        leases.applyPolicy(.default)
        paused = false
    }

    public func observePhysical(_ sticks: [JoystickData]) -> Bool {
        physical = sticks.contains { stick in
            stick.buttons != 0 || stick.povs.contains { $0 != -1 } || stick.axes.contains { $0 != 0 }
        }
        _ = input.setHuman(.physicalInput, active: physical)
        return physical && engaged
    }

    /// 在取控制快照、处理 IPC 与读监控页时推进。即便其他读请求已经抽走了租约，也不能留下孤立使能位。
    public func stopReason(_ context: AIDesktopContext, record: (AIJSON) -> Void = { _ in }) -> String? {
        leases.pollDue()
        let events = leases.drainEvents()
        for event in events { record(AIIPC.eventJSON(event)) }
        guard engaged else { return nil }
        if let blocked = context.blocked { return blocked }
        if paused || physical { return "human_intervention" }
        if owner != nil && !context.safety.currentlyEnabled { return "operator_disabled" }
        if owner != nil && leases.activeLease == nil { return "lease_expired" }
        if leases.effectiveLevel <= .readOnly { return "idle_revoked" }
        if events.contains(where: { if case .breakerTripped = $0 { return true }; return false }) { return "breaker_tripped" }
        return nil
    }

    private func checkRelaxation(_ context: AIDesktopContext, control: Bool) throws {
        guard !context.safety.currentlyEnabled, !context.robotEnabled, !context.occupied, !physical, !engaged else {
            throw AIDenial(code: .deniedByPolicy, reason: "policy_relaxation_requires_disabled")
        }
        if control {
            guard context.safety.globalEstopReady, context.monitored, context.safety.watchdogHealthy,
                  !context.safety.estopEngaged, !context.safety.remoteEstopReported else {
                throw AIDenial(code: .blockedBySafetyGate, reason: "desktop_safety_unavailable")
            }
        }
    }

    /// 混合改动只要有一项放宽就必须过运行态锁。Off / Read-Only 不授予任何控制能力。
    public func update(_ proposed: AIPolicy, context: AIDesktopContext) throws -> Bool {
        let restrictions = proposed.guardrails
        guard proposed.level <= .askBeforeAct, !restrictions.allowRealRobot, !restrictions.allowRestartRobotCode,
              !restrictions.allowRebootRoboRIO else { throw AIDenial(code: .deniedByPolicy, reason: "simulation_only") }
        let old = policy.current
        let change = AIPolicy.compare(from: old, to: proposed)
        let controls = proposed.level > .readOnly
        let restores = proposed.level > leases.effectiveLevel
        let removesApproval = old.level == .askBeforeAct && proposed.level == .simOnly
        // 关闭会抹掉护栏。降到标准只读预设时，续租间隔等默认值不构成放权。
        // 只读档自定义的限幅则和控制档一样受运行态锁约束。
        let revoke = proposed.level == .off || (old.level > .readOnly && proposed == .headlessReadOnly)
        if restores || removesApproval || (!revoke && change.isRelaxation) {
            try checkRelaxation(context, control: controls)
        }
        if proposed == old && !restores { return false }
        let tighten = change.isTightening || (old.level == .simOnly && proposed.level == .askBeforeAct)
        if tighten { invalidateControl("policy_tightened") }
        approvals.invalidateAll()
        generation &+= 1
        if proposed.level == .off { cutOff(); return true }
        _ = policy.humanUpdate(to: proposed, controlActive: false)
        leases.applyPolicy(proposed)
        return tighten
    }

    public func resume(_ context: AIDesktopContext) throws {
        try checkRelaxation(context, control: true)
        guard !physical, level != .off else { throw AIDenial(code: .deniedByPolicy, reason: "resume_unavailable") }
        paused = false
    }

    public func decide(id: String, approve: Bool, context: AIDesktopContext) throws {
        if !approve { try approvals.reject(id); return }
        guard !paused, !physical, context.blocked == nil, leases.effectiveLevel > .readOnly else {
            throw AIDenial(code: .blockedBySafetyGate, reason: "approval_blocked")
        }
        _ = try approvals.approve(id)
    }

    public func authorize(_ method: String, params: AIJSON, session: String, waiting: String?,
                          context: AIDesktopContext) throws -> AIDesktopEffect {
        guard clients[session] != nil else { throw AIDenial(code: .unauthorized, reason: "session_closed") }
        lastCommand = method
        if method == "disable" || method == "practice.stop" {
            let byOwner = owner == session
            var result: [String: AIJSON] = ["disabled": .bool(engaged), "byOwner": .bool(byOwner), "lastEnd": lastEnd]
            if let lease = leases.activeLease {
                result["leaseId"] = .int(lease.id)
                result["lastEnd"] = ["leaseId": .int(lease.id), "reason": byOwner ? "disabled_by_owner" : "disabled_by_stop_request"]
            }
            return .disable(.object(result))
        }
        if method == "input.clear" {
            if params["slot"].isNull { input.clear(); awaitingFrame.removeAll() }
            else if let slot = params["slot"].intValue, (0..<6).contains(slot) {
                input.clear(slot: Int(slot))
                awaitingFrame[Int(slot)] = nil
            }
            else { throw AIDenial(code: .invalidArgument, reason: "invalid_slot") }
            return .updated
        }
        if let denial = gate.cooldownDenial() { throw denial }
        guard !paused, !physical else { throw AIDenial(code: .abortedByHuman, reason: "human_intervention") }
        guard context.blocked == nil, let target = context.target else {
            let denial = AIDenial(code: .blockedBySafetyGate, reason: context.blocked ?? "non_loopback_target")
            if waiting == nil { leases.noteRejection(denial) }
            throw denial
        }
        let effective = gate.effectivePolicy
        let rules = effective.guardrails
        let busy = AIDenial(code: .deniedByPolicy, reason: "control_occupied")
        let invalid = AIDenial(code: .invalidArgument, reason: "invalid_control_arguments")
        func allow(_ action: AIAction) throws {
            if let denial = gate.adjudicate(action, recordsActivity: false) { throw denial }
        }
        func approval() throws -> String? {
            let binding = AIApprovalQueue.Request(session: session, method: method, target: target.host,
                                                  params: params, leaseID: leases.activeLease?.id)
            if let waiting { return try approvals.finish(waiting, request: binding) ? nil : waiting }
            if effective.level == .askBeforeAct || (method == "enable" && rules.requirePerEnableApproval) {
                return try approvals.enqueue(binding)
            }
            return nil
        }
        switch method {
        case "lease.renew":
            guard owner == session, let id = params["leaseId"].intValue else { throw invalid }
            _ = try leases.renew(leaseID: id, session: session).get()
        case "mode.set", "enable":
            guard !active, !context.safety.currentlyEnabled, !context.robotEnabled else { throw busy }
            let name = params["mode"].isNull && method == "enable" ? "teleop" : params["mode"].stringValue
            guard let name, let mode = AIRobotMode(rawValue: name), mode != .practice else { throw invalid }
            let ni: NIMode = mode == .autonomous ? .autonomous : mode == .test ? .test : .teleoperated
            if method == "mode.set" {
                try allow(.setMode(mode: mode, target: target))
                if let id = try approval() { return .wait(id) }
                approvals.invalidateAll()
                leases.noteActivity()
                return .mode(ni)
            }
            guard let duration = params["duration"].doubleValue else { throw invalid }
            try allow(.enable(mode: mode, target: target, duration: duration))
            if let id = try approval() { return .wait(id) }
            let lease = try leases.requestLease(session: session, mode: mode, target: target, duration: duration,
                                                approved: waiting != nil, safety: context.safety).get()
            ownerLeaseID = lease.id
            approvals.invalidateAll()
            owner = session
            return .enable(ni)
        case "input.set":
            guard owner == session, context.safety.currentlyEnabled, leases.activeLease?.session == session else { throw busy }
            let raw = try AIControlInput.parse(params)
            try allow(.virtualInput(target: target))
            if let id = try approval() { return .wait(id) }
            guard case .applied = input.inject(slot: raw.slot, axes: raw.axes, buttons: raw.buttons, povs: raw.povs) else { throw busy }
            let actual = input.current()[raw.slot]
            func sample(_ axes: [Double], _ buttons: UInt64, _ povs: [Int32]) -> AIJSON {
                ["axes": .array(axes.map(AIJSON.double)), "buttons": .string(String(buttons, radix: 16)),
                 "povs": .array(povs.map { .int(Int64($0)) })]
            }
            inputSequence &+= 1
            awaitingFrame[raw.slot] = inputSequence
            inputs.push(["id": .int(inputSequence), "sent": .null, "slot": .int(Int64(raw.slot)), "session": .string(session),
                         "requested": sample(raw.axes, raw.buttons, raw.povs),
                         "applied": sample(actual.axes, actual.buttons, actual.povs)])
            leases.noteActivity()
        case "nt.set":
            guard writing == nil, owner == session || (!context.safety.currentlyEnabled && !context.robotEnabled) else { throw busy }
            guard let name = params["topic"].stringValue, let value = NT4Client.Value(typed: params),
                  AIJSON.encode(params).count <= 12_288 else { throw invalid }
            try allow(.nt4Write(topic: name, target: target))
            if let id = try approval() { return .wait(id) }
            writing = session
            return .write(AIDesktopWrite(topic: name, value: value, policy: effective, generation: generation, session: session))
        default:
            throw AIDenial(code: .unavailable, reason: "desktop_method_not_available")
        }
        return .updated
    }

    /// 只有 UDP 发送成功才填 sent。记录 NI 编解码后的实际轴值，不能把被抢占或未抢到帧的请求算作下发。
    public func transmitted(_ identifiers: [Int: Int64], joysticks: [JoystickData]) {
        for (slot, id) in identifiers where joysticks.indices.contains(slot) {
            if awaitingFrame[slot] == id { awaitingFrame[slot] = nil }
            let stick = joysticks[slot]
            inputs.recordTransmission(id, ["axes": .array(stick.axes.map { .double(Double($0)) }),
                "buttons": .string(String(stick.buttons, radix: 16)), "povs": .array(stick.povs.map { .int(Int64($0)) })])
        }
    }

    public func valid(_ write: AIDesktopWrite) -> Bool {
        writing == write.session && clients[write.session] != nil && generation == write.generation && !paused && !physical
    }

    public func finish(_ write: AIDesktopWrite, sent: Bool, previous: AIJSON) {
        guard valid(write) else { return }
        writing = nil
        if sent {
            leases.noteActivity()
            writes.push(["topic": AIUntrustedData(write.topic, source: .nt4Topic).json,
                         "session": .string(write.session), "untrusted": true, "before": previous, "after": write.value.json])
        }
    }

    public func status(_ context: AIDesktopContext) -> AIJSON {
        ["enabled": .bool(context.safety.currentlyEnabled), "connected": .bool(context.safety.commConnected),
         "mode": .int(Int64(context.mode.rawValue)), "lease": leases.activeLease?.json ?? .null, "lastEnd": lastEnd,
         "virtualInput": virtualInput.json, "globalStopReady": .bool(context.safety.globalEstopReady),
         "estop": .bool(context.safety.estopEngaged), "remoteEstop": .bool(context.safety.remoteEstopReported),
         "watchdogHealthy": .bool(context.safety.watchdogHealthy), "monitored": .bool(context.monitored),
         "loopback": .bool(context.target != nil), "paused": .bool(paused)]
    }

    public func snapshot(_ context: AIDesktopContext, listening: Bool) -> AIJSON {
        ["policy": policy.current.json, "lease": leases.summary().json, "paused": .bool(paused),
         "sessions": .array(clients.keys.sorted().compactMap { clients[$0] }), "listening": .bool(listening),
         "owner": owner.map(AIJSON.string) ?? .null, "lastCommand": lastCommand.map(AIJSON.string) ?? .null,
         "lastStop": lastStop.map(AIJSON.string) ?? .null, "pending": .array(approvals.pending),
         "target": context.peer.map(AIJSON.string) ?? .null, "safety": status(context),
         "virtualInput": virtualInput.json, "inputHistory": inputs.json, "ntWrites": writes.json,
         "arbitration": .string(physical ? "physical" : owner == nil ? "neutral" : "virtual")]
    }
}
