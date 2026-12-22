// DSCoreRoomBench — 场景（二）：撤去放行条件、房主移出成员、成员链路断开与恢复、房主退出。
import Foundation
import DSCore
import DSCoreFFI

extension BenchRun {
    // MARK: 2P-1.8 统一起跑与 Teleop 再使能前撤去放行条件

    func scenarioGateLoss() throws {
        begin("2P-1.8", "统一起跑与 Teleop 再使能前撤去放行条件")
        // ① 真机制：武装期把全局停机监听报成未就绪。这是真实事件，桥接层当场中止，等不到起跑。
        playMatch("gate-loss-armed", item: "2P-1.8", participants: ["H", "A", "B"], auto: 4, transition: 2, teleop: 4,
                  hooks: Hooks(afterArmed: { startIn in
                      let b = self.memberB
                      let lost = b.call(["cmd": "globalStop", "state": "permissionRequired"])
                      self.noteLatency("武装期撤去全局停机监听", b, lost)
                      let aborted = b.wait(timeout: 1) { _ in self.runState(b) == "aborted" && self.runReason(b) == "globalStopLost" }
                      let unready = benchWait(timeout: 2) { (self.member(named: "Blue 2")?["isReady"] as? Bool) == false }
                      self.check("2P-1.8", "武装期（倒数 \(String(format: "%.1f", startIn)) 秒）撤去全局停机监听：B 当场作废本局（globalStopLost）、同意收回，房主快照里 B 不再是 Ready",
                                 aborted && unready, "run=\(self.runState(b)) reason=\(self.runReason(b))")
                      _ = b.call(["cmd": "globalStop", "state": "ready"])
                  }, expectedNotStarting: ["B"]), completesNaturally: false)
        expectNeverEnabled("gate-loss-armed", "B", item: "2P-1.8", what: "武装期门禁失效的 B 整局")

        // ② 竞态注入：起跑前最后一瞬撤去放行条件，到点才被门禁拦下 → startRefused
        playMatch("race-start", item: "2P-1.8", participants: ["H", "A", "B"], auto: 4, transition: 2, teleop: 4,
                  hooks: Hooks(beforeStart: {
                      _ = self.memberB.call(["cmd": "gateOverride", "refusal": "notConnected"])
                  }, expectedNotStarting: ["B"]), completesNaturally: false)
        let bView = benchPath(memberB.status(), "room.run") as? [String: Any] ?? [:]
        check("2P-1.8", "起跑前最后一瞬撤去放行条件：到点不起跑，本局作废 startRefused、refusal = notConnected",
              runState(memberB) == "aborted" && (bView["reason"] as? String) == "startRefused"
                  && (bView["refusal"] as? String) == "notConnected",
              "run=\(bView)")
        expectNeverEnabled("race-start", "B", item: "2P-1.8", what: "起跑被拒的 B 整局")
        _ = memberB.call(["cmd": "gateOverride"])

        // ③ 竞态注入：Teleop 再使能前撤去放行条件 → teleopRefused
        playMatch("race-teleop", item: "2P-1.8", participants: ["H", "A", "B"], auto: 4, transition: 2, teleop: 4,
                  hooks: Hooks(beforeTeleop: {
                      _ = self.memberA.call(["cmd": "gateOverride", "refusal": "watchdogUnhealthy"])
                      // 负对照：往 A 的控制包记录里做手脚（正常联测里什么也不做）。做在局内、锚点（过渡段失能）之后：
                      // 零使能断言要到收尾才判，「之后不再写记录」这类手脚离窗口终点足够远，才看得出记录断了
                      self.negativeControl("race-teleop", "A", at: .beforeTeleop)
                  }), completesNaturally: false)
        let aView = benchPath(memberA.status(), "room.run") as? [String: Any] ?? [:]
        check("2P-1.8", "Teleop 再使能前撤去放行条件：过渡段之后不再使能，本局作废 teleopRefused、refusal = watchdogUnhealthy",
              runState(memberA) == "aborted" && (aView["reason"] as? String) == "teleopRefused"
                  && (aView["refusal"] as? String) == "watchdogUnhealthy",
              "run=\(aView)")
        expectNeverEnabled("race-teleop", "A", item: "2P-1.8", what: "Teleop 被拒的 A 自这一局的第一个失能包（过渡段）之后", after: .firstDisable)
        _ = memberA.call(["cmd": "gateOverride"])

        // ④ 真机制：Auto 段把全局停机监听报成未就绪，当场失能并中止
        playMatch("gate-loss-auto", item: "2P-1.8", participants: ["H", "A", "B"], auto: 5, transition: 2, teleop: 4,
                  hooks: Hooks(duringAuto: { _ in
                      let lost = self.memberA.call(["cmd": "globalStop", "state": "permissionRequired"])
                      self.noteLatency("Auto 段撤去全局停机监听", self.memberA, lost)
                      let aborted = self.memberA.wait(timeout: 1) { _ in !self.isEnabled(self.memberA) && self.runReason(self.memberA) == "globalStopLost" }
                      self.check("2P-1.8", "Auto 段撤去全局停机监听：A 当帧失能并作废本局（globalStopLost），H 与 B 不受影响",
                                 aborted && self.isEnabled(self.host) && self.isEnabled(self.memberB), "reason=\(self.runReason(self.memberA))")
                      _ = self.memberA.call(["cmd": "globalStop", "state": "ready"])
                  }, beforeStartCommand: {
                      // 负对照：在下一局（就是这一局）开赛命令之前，往上一段零使能窗口原先漏检的那一段里塞一个使能包（正常联测里什么也不做）。
                      // 上一段是 race-teleop 里 A 自过渡段失能之后到它再一次被武装之前；原先窗口提前 50 ms 收尾，这个包查不到（#373）
                      self.negativeControl("gate-loss-auto", "A", at: .beforeStartCommand)
                  }), completesNaturally: false)
        expectNeverEnabled("gate-loss-auto", "A", item: "2P-1.8", what: "Auto 段门禁失效的 A 自失能之后", after: .firstDisable)
    }

    /// 一条「这段时间里不该有使能包」的断言从哪儿起算：整局（编排器发出开赛命令那一刻），或这个实例这一局的第一个失能包
    /// （首个 Auto 使能包之后的首个失能包：全员跑完的局里就是过渡段，中途被本机停机或门禁拦下的实例是它出事那一帧）。
    /// 武装之后到统一开赛之前的倒数段另成一类（armed）：按局次记录每局每个参赛实例派生，窗口两端见 CountdownWindow。
    enum After: String {
        case start
        case firstDisable
        case armed
    }

    /// 登记一条断言：某个实例在一局的某个时刻之后不该再有使能包。
    ///
    /// 场景里只登记，收尾之后由 evaluateZeroEnableWindows 逐条判。当场判有两个毛病：记录由实例进程异步落盘，
    /// 读到的可能还没写完；更要紧的是记录在断言之后才停写、或实例在断言之后才偷偷使能，当场都看不出来。
    /// 收尾之后记录不再变动，窗口也能一直延伸到这个实例下一次被武装之前（或它的进程结束）。
    func expectNeverEnabled(_ label: String, _ identifier: String, item: String, what: String, after: After = .start) {
        guard rounds.contains(where: { $0.label == label }) else {
            check(item, "\(label)：找不到这一局的记录", false, "")
            return
        }
        zeroEnableWindows.append(ZeroEnableWindow(label: label, item: item, what: what, instance: identifier, after: after))
    }

    /// 联测计划里各场景登记的零使能断言：哪一局、哪个实例、从哪里起算（#407）。
    /// 上面那些 expectNeverEnabled 的调用要与这张表一致——两边各写一遍，登记清单少了哪一条、或者多出一条对不上的，都对得出来
    /// （见 EvidenceFiles.auditZeroEnableRegistry）。倒数段不在此列：那一类按局次记录派生，每局每个参赛实例一段。
    static let plannedZeroEnableWindows: [(label: String, instance: String, after: After)] = [
        ("gate-loss-armed", "B", .start), ("race-start", "B", .start), ("race-teleop", "A", .firstDisable), ("gate-loss-auto", "A", .firstDisable),
        ("link-cut", "A", .firstDisable), ("link-blackhole", "A", .firstDisable), ("host-crash", "A", .start), ("host-quit", "A", .start),
    ]

    // MARK: 2P-1.5 房主权限：移出成员

    func scenarioKick() {
        begin("2P-1.5", "房主移出成员")
        let b = memberB
        playMatch("kick", item: "2P-1.5", participants: ["H", "A", "B"], auto: 6, transition: 2, teleop: 4,
                  hooks: Hooks(duringAuto: { _ in
                      let selfOut = self.host.room("kick_member", ["memberID": 1])
                      let memberOut = self.memberA.room("kick_member", ["memberID": self.memberID("Blue 2")])
                      let nobody = self.host.room("kick_member", ["memberID": 99])
                      self.check("2P-1.5", "不能移出房主自己（forbidden）；成员移出不了别人（notHosting）；没有这个成员（unknownMember）",
                                 selfOut["code"] as? String == "forbidden" && memberOut["code"] as? String == "notHosting"
                                     && nobody["code"] as? String == "unknownMember",
                                 "\(selfOut["code"] ?? "ok") / \(memberOut["code"] ?? "ok") / \(nobody["code"] ?? "ok")")
                      let (kickTiming, reply) = self.host.roomWithTiming("kick_member", ["memberID": self.memberID("Blue 2")])
                      let stopped = b.wait(timeout: 1) { _ in !self.isEnabled(b) && self.runReason(b) == "roomDroppedByHost" }
                      self.check("2P-1.5", "房主移出 B：B 当帧失能并作废本局（roomDroppedByHost）", (reply["ok"] as? Bool) == true && stopped,
                                 "\(reply["code"] ?? "ok") reason=\(self.runReason(b))")
                      // 包级证据：B 在房主处理完移出命令之后发出首个失能包，并且到下一局被武装之前不再使能（#327）
                      self.noteLatency("房主移出 B", b, kickTiming)
                      let gone = b.wait(timeout: 12) { benchText($0, "room.role") == "none" }
                      let released = benchWait(timeout: 2) { self.member(named: "Blue 2") == nil }
                      self.check("2P-1.5", "被移出的 B 重连凭证作废，退回入口（role = none）；站位随即释放，房主名单里不再有 B",
                                 gone && released, "role=\(benchText(b.status(), "room.role") ?? "nil") 名单=\(self.member(named: "Blue 2") ?? [:])")
                      self.check("2P-1.5", "移人不影响别的车：H 与 A 仍在使能", self.isEnabled(self.host) && self.isEnabled(self.memberA), "")
                      // B 重新入房：这一局还在进行，不补入。重新入房时局次记录从头数（idle），不会被重新武装
                      //（事件环里不出现新的 matchArmed），运行态照旧锁着
                      func armedCount() -> Int {
                          (benchPath(b.status(), "room.events") as? [[String: Any]] ?? []).filter { ($0["kind"] as? String) == "matchArmed" }.count
                      }
                      let armedBefore = armedCount()
                      _ = b.room("join", ["roomCode": self.roomCode, "name": "Blue 2", "hostAddress": "127.0.0.1", "port": Int(self.roomPort), "loopback": true])
                      let back = b.wait(timeout: 5) { benchText($0, "room.stage") == "inRoom" }
                      Thread.sleep(forTimeInterval: 0.5)
                      self.check("2P-1.12", "被移出的 B 重新入房：仍在进行的那一局不补入（未使能、没有新的 matchArmed，局次记录是 \(self.runState(b))，运行态照旧锁着）",
                                 back && armedCount() == armedBefore && !self.isEnabled(b) && self.runState(b) == "idle"
                                     && benchFlag(b.status(), "room.controlsLocked"),
                                 "stage=\(benchText(b.status(), "room.stage") ?? "nil") run=\(self.runState(b)) locked=\(benchFlag(b.status(), "room.controlsLocked")) matchArmed \(armedBefore) → \(armedCount())")
                      // 负对照：往 B 的记录里追加一个带使能位的包（正常联测里什么也不做）。等 B 确实失能之后再做：
                      // 事件那一瞬还在使能的常规包不算，追加得太早会落在首个失能包之前
                      self.negativeControl("kick", "B", at: .kick)
                  }), completesNaturally: false, backToIdle: ["B"])
    }

    // MARK: 2P-1.12 成员链路断开与恢复

    func scenarioLinkBreak() throws {
        begin("2P-1.12", "成员链路断开与恢复")
        let a = memberA
        // A 离开直连，改经中继入房
        let left = a.room("leave")
        let out = a.wait(timeout: 3) { benchText($0, "room.role") == "none" }
        check("2P-1.12", "A 主动离房：回到不在房间里", (left["ok"] as? Bool) == true && out, "\(left["code"] ?? "ok")")
        let gone = benchWait(timeout: 3) { self.member(named: "Blue 1") == nil }
        check("2P-1.12", "房主名单里不再有 A", gone, "\(member(named: "Blue 1") ?? [:])")
        guard let log = JSONLWriter(path: options.out + "/relay.jsonl") else { throw BenchProcessError.failed("无法创建中继日志") }
        relayLog = log
        let relay = LinkRelay(listenPort: relayPort, upstreamPort: roomPort, log: log)
        self.relay = relay
        try relay.start()
        verifyPlannedPortsBound([relayPort], what: "链路中继的监听端口", evidence: "sockets-relay-port.txt")
        _ = a.room("join", ["roomCode": roomCode, "name": "Blue 1", "hostAddress": "127.0.0.1", "port": Int(relayPort), "loopback": true])
        let inRoom = a.wait(timeout: 5) { benchText($0, "room.stage") == "inRoom" }
        let aRoom = benchPath(a.status(), "room") as? [String: Any] ?? [:]
        check("2P-1.12", "A 改经中继手填地址入房（127.0.0.1:\(relayPort) → 房主 \(roomPort)）：成员号 \(benchNumber(aRoom, "memberID") ?? 0)，链路 \(benchText(aRoom, "link") ?? "?")",
              inRoom && benchText(aRoom, "link") == "connected", "stage=\(aRoom["stage"] ?? "nil")")

        // ① 确定断链：中继切断，成员当场读到 EOF
        playMatch("link-cut", item: "2P-1.12", participants: ["H", "A", "B"], auto: 8, transition: 2, teleop: 4,
                  hooks: Hooks(duringAuto: { _ in
                      try? relay.setMode(.cut)
                      let cut = benchNowNS()
                      self.latencyMoments.append(LatencyMoment(name: "成员链路确定断开（中继切断，成员读到 EOF）", instance: "A", at: cut, issued: cut, limitMilliseconds: 200))
                      let stopped = a.wait(timeout: 1) { _ in !self.isEnabled(a) && self.runReason(a) == "roomHostLost" }
                      let stage = benchText(a.status(), "room.stage") ?? "nil"
                      self.check("2P-1.12", "成员链路确定断开：A 当帧失能并中止本机局次（roomHostLost），stage = \(stage)", stopped && stage == "hostLost",
                                 "enabled=\(self.isEnabled(a)) reason=\(self.runReason(a)) stage=\(stage)")
                      self.check("2P-1.12", "其他车不受影响：H、B 仍在使能", self.isEnabled(self.host) && self.isEnabled(self.memberB), "")
                      // 趁 A 还停在 hostLost（约 1 秒后它才开始尝试重连，重连途中报的是 notInRoom）
                      let refused = a.room("set_ready", ["ready": true])
                      self.check("2P-1.7", "房主失联时 Ready 被拒：hostLost", refused["code"] as? String == "hostLost", "\(refused["code"] ?? "ok")")
                      // 房主不是一看到连接断开就判失联：它按成员超时（5 秒没有心跳）才把 A 标成离线
                      let sawFrom = benchNowNS()
                      let hostSaw = benchWait(timeout: 7) { (self.member(named: "Blue 1")?["isConnected"] as? Bool) == false }
                      let sawAfter = Double(benchNowNS() &- sawFrom) / 1_000_000_000
                      self.check("2P-1.12", "房主把 A 判为失联（isConnected = false）：连接确定断开之后仍按成员超时判定，编排器在 \(String(format: "%.2f", sawAfter)) 秒后观察到（memberTimeout = 5 秒）",
                                 hostSaw, "\(self.member(named: "Blue 1") ?? [:])")
                  }, beforeTeleop: {
                      try? relay.setMode(.forward)
                      let back = a.wait(timeout: 8) { benchText($0, "room.stage") == "inRoom" && benchText($0, "room.link") == "connected" }
                      let view = a.status()
                      let ready = benchPath(view, "room.local") as? [String: Any] ?? [:]
                      let station = benchNumber(ready, "station") ?? -1
                      self.check("2P-1.12", "链路恢复后 A 以原身份接回（这一局还在进行）：保持失能、未 Ready，本机局次仍是 \(self.runState(a))，没有被重新武装；房间站位 \(station)",
                                 back && !self.isEnabled(a) && !benchFlag(view, "room.ready.consent") && (ready["isReady"] as? Bool) == false
                                     && self.runState(a) == "aborted",
                                 "stage=\(benchText(view, "room.stage") ?? "nil") enabled=\(self.isEnabled(a)) consent=\(benchFlag(view, "room.ready.consent")) run=\(self.runState(a))")
                      // 接回之后房间还在比赛中：重新 Ready 被拒，也不会自动重新 Ready
                      let late = a.room("set_ready", ["ready": true])
                      self.check("2P-1.7", "接回后房间还在比赛中，重新 Ready 被拒（\(late["code"] ?? "ok")），不会自动重新 Ready",
                                 (late["ok"] as? Bool) == false && !benchFlag(a.status(), "room.ready.consent")
                                     && (benchPath(a.status(), "room.local") as? [String: Any] ?? [:])["isReady"] as? Bool == false,
                                 "居然被接受了")
                      // 接回之后 Teleop 到来：不补入进行中的局次
                      Thread.sleep(forTimeInterval: 1.4)
                      self.check("2P-1.12", "接回之后 Teleop 开始，A 没有被补入使能（房主与 B 在 Teleop 使能）",
                                 !self.isEnabled(a) && self.isEnabled(self.host) && self.isEnabled(self.memberB), "A enabled=\(self.isEnabled(a))")
                  }), completesNaturally: false)
        expectNeverEnabled("link-cut", "A", item: "2P-1.12", what: "断链的 A 自断链失能之后（含重新接回）", after: .firstDisable)

        // ② 链路哑掉（相当于拔线）：两头都收不到，只能靠心跳超时发现
        playMatch("link-blackhole", item: "2P-1.12", participants: ["H", "A", "B"], auto: 14, transition: 2, teleop: 3,
                  hooks: Hooks(duringAuto: { _ in
                      try? relay.setMode(.blackhole)
                      let muted = benchNowNS()
                      self.latencyMoments.append(LatencyMoment(name: "成员链路哑掉（相当于拔线，只能靠心跳超时发现）", instance: "A", at: muted, issued: muted, limitMilliseconds: nil))
                      let detected = a.wait(timeout: 9) { _ in !self.isEnabled(a) && self.runReason(a) == "roomHostLost" }
                      let elapsed = Double(benchNowNS() &- muted) / 1_000_000_000
                      self.check("2P-1.12", String(format: "链路哑掉后 A 靠心跳超时发现房主失联并失能：编排器在 %.2f 秒时观察到（hostTimeout = 5 秒，不是即时发现）", elapsed),
                                 detected && elapsed > 4.5 && elapsed < 7.5, "detected=\(detected) elapsed=\(elapsed)")
                      self.check("2P-1.12", "其他车不受影响：H、B 仍在使能", self.isEnabled(self.host) && self.isEnabled(self.memberB), "")
                      let hostSaw = benchWait(timeout: 4) { (self.member(named: "Blue 1")?["isConnected"] as? Bool) == false }
                      self.check("2P-1.12", "房主这边同样靠成员超时把 A 判为失联（isConnected = false）", hostSaw, "\(self.member(named: "Blue 1") ?? [:])")
                      Thread.sleep(forTimeInterval: 0.5)
                      try? relay.setMode(.forward)
                      let back = a.wait(timeout: 10) { benchText($0, "room.stage") == "inRoom" && benchText($0, "room.link") == "connected" }
                      self.check("2P-1.12", "转发恢复后 A 接回：保持失能、未 Ready，本机局次仍是 \(self.runState(a))",
                                 back && !self.isEnabled(a) && !benchFlag(a.status(), "room.ready.consent") && self.runState(a) == "aborted",
                                 "stage=\(benchText(a.status(), "room.stage") ?? "nil") run=\(self.runState(a))")
                  }), completesNaturally: false)
        expectNeverEnabled("link-blackhole", "A", item: "2P-1.12", what: "链路哑掉的 A 自失联失能之后（含重新接回）", after: .firstDisable)
    }

    // MARK: 2P-1.12 房主退出

    func scenarioHostExit() throws {
        begin("2P-1.12", "房主退出")
        let members = ["A", "B", "C"]
        // ① 异常退出（kill -9）：来不及关房，成员只能等心跳超时
        armMatch("host-crash", item: "2P-1.12", participants: ["H", "B"], auto: 6, transition: 2, teleop: 4,
                 hooks: Hooks(duringAuto: { _ in
                     let process = self.host.process
                     let killed = benchNowNS()
                     self.noteLaunchEnd("H", at: killed)
                     kill(self.host.pid, SIGKILL)
                     let exited = benchWait(timeout: 3) { !(process?.isRunning ?? false) }
                     self.latencyMoments.append(LatencyMoment(name: "房主异常退出（kill -9，没有关房帧）", instance: "B", at: killed, issued: killed, limitMilliseconds: 200))
                     let b = self.memberB
                     let stopped = b.wait(timeout: 1) { _ in !self.isEnabled(b) && self.runReason(b) == "roomHostLost" }
                     let stage = benchText(b.status(), "room.stage") ?? "nil"
                     self.check("2P-1.12", "房主异常退出：成员 B 当帧失能并中止本机局次（roomHostLost），stage = \(stage)", exited && stopped && stage == "hostLost",
                                "exited=\(exited) enabled=\(self.isEnabled(b)) reason=\(self.runReason(b)) stage=\(stage)")
                     self.check("2P-1.12", "没参赛的 A、C 同步失能", members.allSatisfy { !self.isEnabled(self.instance($0)) }, "")
                 }))
        if let index = rounds.lastIndex(where: { $0.label == "host-crash" }) {
            rounds[index].endedAt = benchNowNS()
            rounds[index].completesNaturally = false
        }
        // 没有关房帧：成员等房主回来，roomLostTimeout（30 秒）到了才认定房间结束
        let gaveUp = benchWait(timeout: 40) { members.allSatisfy { benchText(self.instance($0).status(), "room.role") == "none" } }
        let stayedDisabled = members.allSatisfy { !self.isEnabled(self.instance($0)) && !benchFlag(self.instance($0).status(), "room.ready.consent") }
        check("2P-1.12", "等不到房主：成员等到房间丢失上限（30 秒）后认定房间结束、退出房间；这期间始终失能、未 Ready", gaveUp && stayedDisabled,
              members.map { "\($0)=\(benchText(self.instance($0).status(), "room.role") ?? "nil")/\(self.isEnabled(self.instance($0)))" }.joined(separator: " "))
        for identifier in members {
            let events = benchPath(instance(identifier).status(), "room.events") as? [[String: Any]] ?? []
            let ended = events.filter { ($0["kind"] as? String) == "roomEnded" }.map { ($0["value"] as? String) ?? "" }
            let viaRelay = identifier == "A"
            check("2P-1.12", "\(identifier)\(viaRelay ? "（经中继，重连请求发得出去但没有回音）" : "") 的房间事件：房间丢失上限到点记 roomEnded / hostLost（实际 \(ended.last ?? "无")）",
                  ended.last == "hostLost", "\(events.map { "\($0["kind"] ?? "")/\($0["value"] ?? "")" })")
        }
        expectNeverEnabled("host-crash", "A", item: "2P-1.12", what: "房主异常退出那一局里没参赛的 A")

        // ② 房主重启、重新建房（系统随机源），成员重新入房
        try startInstance("H", name: "Red 1", gate: "listener")
        check("2P-1.12", "房主重启后连回自己的模拟器", host.wait(timeout: 10) { benchText($0, "commState") == "connected" }, "")
        let created = host.room("host_create", ["hostName": "Red 1", "loopback": true, "port": Int(roomPort)])
        let secondCode = created["roomCode"] as? String ?? ""
        check("2P-1.12", "房主用系统随机源重新建房：房间码「\(secondCode)」是 6 位数字字符串\(secondCode.hasPrefix("0") ? "，这次同样带前导零" : "（这次首位不是 0）")",
              (created["ok"] as? Bool) == true && secondCode.count == 6 && secondCode.utf8.allSatisfy { (0x30...0x39).contains($0) }, "\(created["code"] ?? "ok")")
        roomCode = secondCode
        let aBack = rejoinA(viaRelay: true)
        check("2P-1.12", "A 经中继重新入房", aBack, "")
        for identifier in ["B", "C"] {
            _ = instance(identifier).room("join", ["roomCode": roomCode, "name": instance(identifier).name, "hostAddress": "127.0.0.1", "port": Int(roomPort), "loopback": true])
        }
        let rejoined = benchWait(timeout: 6) { members.allSatisfy { benchText(self.instance($0).status(), "room.stage") == "inRoom" } }
        let roster = benchPath(host.status(), "room.snapshot.members") as? [[String: Any]] ?? []
        check("2P-1.12", "三名成员重新入房（A 仍经中继）：\(roster.count) 名成员全部在线", rejoined && roster.count == 4
              && roster.allSatisfy { ($0["isConnected"] as? Bool) == true }, "\(roster.map { "\($0["name"] ?? "?")=\($0["isConnected"] ?? "?")" })")

        // ③ 正常退出：房主先关房，成员当帧失能并离开房间
        armMatch("host-quit", item: "2P-1.12", participants: ["H", "B"], auto: 6, transition: 2, teleop: 4,
                 hooks: Hooks(duringAuto: { _ in
                     let process = self.host.process
                     let quit = benchNowNS()
                     self.noteLaunchEnd("H", at: quit)
                     self.latencyMoments.append(LatencyMoment(name: "房主正常退出（先关房再停）", instance: "B", at: quit, issued: quit, limitMilliseconds: 200))
                     _ = self.host.call(["cmd": "quit"], timeout: 5)
                     let exited = benchWait(timeout: 6) { !(process?.isRunning ?? false) }
                     let status = process?.terminationStatus ?? -1
                     self.check("2P-1.12", "房主进程经正常退出路径结束（退出码 \(status)）", exited && status == 0, "exited=\(exited) status=\(status)")
                     for identifier in members {
                         let handle = self.instance(identifier)
                         // 只有参赛的 B 有局次可中止；没参赛的 A、C 没有局次在跑，只要求失能并离开房间
                         let participating = identifier == "B"
                         let stopped = handle.wait(timeout: 1) { _ in
                             !self.isEnabled(handle) && (!participating || self.runReason(handle) == "roomClosed")
                         }
                         let role = benchText(handle.status(), "room.role") ?? "nil"
                         self.check("2P-1.12", "房主正常退出：\(identifier) \(participating ? "当帧失能并中止本机局次（roomClosed），" : "没参赛、当帧保持失能，")离开房间（role = \(role)）",
                                   stopped && role == "none", "enabled=\(self.isEnabled(handle)) reason=\(self.runReason(handle)) role=\(role)")
                    }
                 }, beforeStartCommand: {
                     // 负对照：房主异常退出 30 秒之后、这一局开赛命令之前，往 B 的记录里追加一个使能包（正常联测里什么也不做）。
                     // 上一段是 B 在房主异常退出之后到它再一次被武装之前；原先 30 秒的兜底抢在武装前面，这个包查不到
                     self.negativeControl("host-quit", "B", at: .beforeStartCommand)
                 }))
        if let index = rounds.lastIndex(where: { $0.label == "host-quit" }) {
            rounds[index].endedAt = benchNowNS()
            rounds[index].completesNaturally = false
        }
        expectNeverEnabled("host-quit", "A", item: "2P-1.12", what: "房主正常退出那一局里没参赛的 A")
        let idle = ["A", "B", "C"].allSatisfy { benchText(self.instance($0).status(), "room.stage") == "idle" && !self.isEnabled(self.instance($0)) }
        check("2P-1.12", "房主退出后三名成员都退回入口（stage = idle）、保持失能，不会自己重连或重新使能", idle, "")
    }

    private func rejoinA(viaRelay: Bool) -> Bool {
        let a = memberA
        _ = a.room("leave")
        _ = a.wait(timeout: 3) { benchText($0, "room.role") == "none" }
        _ = a.room("join", ["roomCode": roomCode, "name": a.name, "hostAddress": "127.0.0.1", "port": Int(viaRelay ? relayPort : roomPort), "loopback": true])
        return a.wait(timeout: 6) { benchText($0, "room.stage") == "inRoom" }
    }
}
