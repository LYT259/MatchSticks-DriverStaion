import Foundation
import DSCore

// ADR-0031 P4 生产安全适配器独立回归目录：28 个急停与安全场景作为完整目录（非某目录子集），
// 使离线证据在 partial=false 下做全量 scenarioPlan 与逐条规则重算，并将允许宣称通过的范围精确钉在 P4 本机安全适配层。

enum IndP4ProductionCatalog {
    static let syncCatalogID = "p4-production-safety-sync-v1"
    static let asyncCatalogID = "p4-production-safety-async-v1"
    static let targetKind = "production-p4-safety-adapter"

    static func specs() -> [IndScenarioSpec] {
        let base = IndMatrixCatalog.fullSpecs().filter { $0.category == "emergency" || $0.category == "safety" }
        return base.map { spec in
            guard spec.id == "safety.returnAndLifecycleNotBlockedByNetwork" else { return spec }
            // P4 的 Return 与生命周期停机是纯本机安全路径（不发网络包、不锁存急停、中止本局）。
            // 非空证明由 S-P4-LOCAL-STOP-NETWORK-FREE 负责：写阻塞故障确已注入 + 两个停机作用域均有本机失能与中止且零 netWrite。
            var s = spec
            s.specificRules = ["S-MEMBERS-FAIL-CLOSED", "S-P4-LOCAL-STOP-NETWORK-FREE"]
            s.params.removeValue(forKey: "requiredDropReasons")
            return s
        }
    }
}

func indP4LocalStopNetworkFreeRule(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
    let id = "S-P4-LOCAL-STOP-NETWORK-FREE"
    let writeBlockFaults = view.events.filter { e -> Bool in
        guard e.type == "faultInjected", let kind = e.text("faultKind") else { return false }
        return kind.contains("writeBlock")
    }
    guard writeBlockFaults.count >= 10 else {
        return .fail(id, "writeBlock fault injection non-vacuity failed: expected >=10 faultInjected writeBlock records, got \(writeBlockFaults.count)")
    }

    for label in ["triggerLocalReturn", "triggerLocalLifecycleStop"] {
        let scopes = view.scopes.orderedScopeIDs.filter {
            view.scopes.labelByScope[$0] == label && view.scopes.kindByScope[$0] == "action"
        }
        guard !scopes.isEmpty else {
            return .fail(id, "expected action scope '\(label)' not found in trace — non-vacuity failed")
        }
        for sid in scopes {
            let writes = view.writesInScope(sid)
            let disables = view.safetyInScope(sid, kind: "disable")
            let aborts = view.safetyInScope(sid, kind: "abortMatch")
            let estopLatches = view.safetyInScope(sid, kind: "estopLatch")
            if !writes.isEmpty {
                return .fail(id, "local stop scope '\(label)' (#\(sid)) emitted \(writes.count) network writes — local stop touched network", seqs: writes.prefix(5).map(\.seq))
            }
            if disables.isEmpty || aborts.isEmpty {
                return .fail(id, "local stop scope '\(label)' (#\(sid)) missing synchronous local disable/abort (disable=\(disables.count), abort=\(aborts.count))")
            }
            if !estopLatches.isEmpty {
                return .fail(id, "local stop scope '\(label)' (#\(sid)) forged Space emergency latch (\(estopLatches.count))", seqs: estopLatches.map(\.seq))
            }
        }
    }
    return .pass(id, "\(writeBlockFaults.count) writeBlock faults armed; Return and lifecycle stop scopes each completed local disable+abort with zero network writes and zero forged estop latch")
}

func p4ProductionSHAOverride() -> String? {
    // validate-all.sh 的 Linux 端用 git archive（无 .git）解包：此时显式提供夹具 SHA（manifest shaSource 标为 explicit-test-fixture）。
    // 有真实 git/CI SHA 的环境返回 nil，让 buildBundle 记录真实运行提交 SHA。
    IndRunIdentity.gitSHA().sha == "unknown" ? "0123456789abcdef0123456789abcdef01234567" : nil
}
