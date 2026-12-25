import Foundation
import DSCore

/// 仅供桌面宿主。这里的操作名永不交给 AIIPC 分派，IPC 端只持有下方的会话代理。
extension CoreBridge: AIDesktopDelegate {
    public func aiCall(_ operation: String, jsonArguments: String) -> String {
        let response: AIJSON
        do {
            guard jsonArguments.utf8.count <= 65_536, let args = try? AIJSON.decode(jsonArguments),
                  let fields = args.objectValue else { throw Self.invalidAIArguments }
            let data = try aiCommand(operation, args, keys: Set(fields.keys))
            response = ["ok": true, "data": data]
        } catch {
            let denial = error as? AIDenial ?? AIDesktopServer.unavailable
            response = ["ok": false, "error": denial.json]
        }
        return response.description
    }

    private static let invalidAIArguments = AIDenial(code: .invalidArgument, reason: "invalid_host_arguments")

    private func aiCommand(_ operation: String, _ args: AIJSON, keys: Set<String>) throws -> AIJSON {
        let invalid = Self.invalidAIArguments
        switch operation {
        case "audit_page", "audit_export":
            let before = args["before"].intValue
            let limit = args["limit"].intValue ?? 50
            guard keys.isSubset(of: ["before", "limit"]), !keys.contains("before") || before != nil,
                  !keys.contains("limit") || args["limit"].intValue != nil, (1...100).contains(limit) else { throw invalid }
            return try auditLog(create: false).desktopPage(before: before, limit: Int(limit), export: operation == "audit_export")
        case "policy_update", "decide": break
        default: guard keys.isEmpty else { throw invalid }
        }
        if let action = AICLIPath.Action(rawValue: String(operation.dropFirst(4))), operation.hasPrefix("cli_") {
            var report: [String: AIJSON]
            if action == .health {
                do {
                    report = try aiConfiguration.cliReport(.health).objectValue ?? [:]
                } catch let denial as AIDenial {
                    report = AICLIPath.healthReport(installed: false, available: false, onPath: false,
                                                    shadowed: false, pathIssue: denial.reason).objectValue ?? [:]
                } catch {
                    report = AICLIPath.healthReport(installed: false, available: false, onPath: false,
                                                    shadowed: false, pathIssue: "unsafe_cli_path").objectValue ?? [:]
                }
            } else {
                report = try aiConfiguration.cliReport(action).objectValue ?? [:]
            }
            let current = withAIControl { aiServer }
            let valid = current?.tokenReady == true
            withAIControl {
                let listening = current === aiServer && current?.listening == true
                report["listening"] = .bool(listening)
                report["tokenReady"] = .bool(listening && valid)
                report["authenticatedSessions"] = .int(Int64(ai.sessionCount))
            }
            return .object(report)
        }
        if operation == "listen" { try aiListen() }
        // 授权先留下意图，落盘失败则原请求仍拿不到令牌。锁内随后再核对卡片与现场安全状态。
        if operation == "decide", keys == ["requestId", "approve"], args["approve"].boolValue == true,
           let server = withAIControl({ aiServer }),
           !server.audit.append(session: "-", action: "desktop.approval_intent", parameters: args, decision: .event) {
            aiFailed(server)
            throw AIDesktopServer.unavailable
        }
        var closing: AIDesktopServer?
        var policyTurnedOff = false
        let (data, log, server) = try withAIControl {
            switch operation {
            case "snapshot", "listen": break
            case "policy_update":
                guard case .success(let proposed) = AIPolicyFile.decode(args) else { throw invalid }
                if try ai.update(proposed, context: aiContextLocked()) {
                    stopForSafetyLocked(reason: "policy_tightened", pauseAI: false)
                }
                if proposed.level == .off {
                    closing = aiCloseLocked()
                    policyTurnedOff = true
                }
            case "pause": stopForSafetyLocked(reason: "pause")
            case "resume": try ai.resume(aiContextLocked())
            case "cutoff":
                stopForSafetyLocked(reason: "cutoff")
                closing = aiCloseLocked()
            case "decide":
                guard keys == ["requestId", "approve"], let id = args["requestId"].stringValue,
                      let approve = args["approve"].boolValue else { throw invalid }
                try ai.decide(id: id, approve: approve, context: aiContextLocked())
            default: throw invalid
            }
            return (ai.snapshot(aiContextLocked(), listening: aiServer?.listening == true), aiAudit, aiServer)
        }
        closing?.interrupt()
        let releaseAudit = operation == "cutoff" || policyTurnedOff
        if releaseAudit { drainAIEvents() }
        defer {
            if releaseAudit {
                aiAuditReleaseHookForTest?()
                releaseAIAudit(log)
            }
        }
        if operation != "snapshot", let log,
           !log.append(session: "-", action: "desktop." + operation, parameters: operation == "listen" ? data["policy"] : args,
                       decision: .event) {
            if let server { aiFailed(server) }
            throw AIDesktopServer.unavailable
        }
        return data
    }

    private func auditLog(create: Bool) throws -> AIAuditLog {
        aiAuditOpen.lock()
        defer { aiAuditOpen.unlock() }
        if let log = withAIControl({ aiAudit }), !(create && log.isReadOnly) { return log }
        let log = try aiConfiguration.audit(create: create)
        withAIControl { aiAudit = log }
        return log
    }

    private func aiListen() throws {
        let epoch = try withAIControl {
            guard ai.level != .off, aiServer == nil, !aiStarting else { throw AIDesktopServer.unavailable }
            aiStarting = true
            return aiEpoch
        }
        aiAuditListenStartHookForTest?()
        var openedLog: AIAuditLog?
        var accepted = false
        defer {
            // 先复位 aiStarting 再判释放，避免失败收尾把本次调用误判为仍在启动而跳过关闭（#516）
            withAIControl { aiStarting = false }
            if !accepted, let openedLog, !openedLog.isReadOnly {
                releaseAIAudit(openedLog)
            }
        }
        let log = try auditLog(create: true)
        openedLog = log
        let server = try AIDesktopServer(configuration: aiConfiguration, control: ai,
                                         audit: log, delegate: self)
        try server.start()
        accepted = withAIControl {
            guard epoch == aiEpoch, ai.level != .off else { return false }
            aiServer = server
            return true
        }
        if !accepted { server.interrupt(); throw AIDesktopServer.unavailable }
    }

    func aiCloseLocked() -> AIDesktopServer? {
        aiEpoch &+= 1
        ai.cutOff()
        let old = aiServer
        aiServer = nil
        return old
    }

    public func aiAttach(_ server: AIDesktopServer, session: String, client: String) -> Bool {
        withAIControl { aiServer === server && ai.attach(session, client: client) }
    }

    public func aiDetach(_ server: AIDesktopServer, session: String) {
        withAIControl {
            if aiServer === server && ai.detach(session) { stopForSafetyLocked(reason: "session_closed") }
        }
    }

    public func aiFailed(_ server: AIDesktopServer) {
        let (old, failedLog) = withAIControl { () -> (AIDesktopServer?, AIAuditLog?) in
            guard aiServer === server else { return (nil, nil) }
            stopForSafetyLocked(reason: "audit_failed")
            let log = (aiAudit === server.audit) ? aiAudit : nil
            return (aiCloseLocked(), log)
        }
        old?.interrupt()
        drainAIEvents()
        releaseAIAudit(failedLog)
    }

    public func aiStatus(_ server: AIDesktopServer) -> AIJSON {
        withAIControl { aiServer === server ? ai.status(aiContextLocked()) : .null }
    }

    public func aiRequest(_ server: AIDesktopServer, session: String, method: String, params: AIJSON,
                          waiting: String?) throws -> AIDesktopReply {
        try withAIControl {
            guard aiServer === server else { throw AIDesktopServer.unavailable }
            let effect = try ai.authorize(method, params: params, session: session, waiting: waiting, context: aiContextLocked())
            return aiApplyLocked(effect)
        }
    }

    public func aiCanWrite(_ server: AIDesktopServer, write: AIDesktopWrite) -> Bool {
        withAIControl(recheck: false) { aiServer === server && ai.valid(write) && aiContextLocked().blocked == nil }
    }

    public func aiWritten(_ server: AIDesktopServer, write: AIDesktopWrite, sent: Bool, previous: AIJSON) {
        withAIControl {
            if aiServer === server { ai.finish(write, sent: sent, previous: previous) }
        }
    }
}
