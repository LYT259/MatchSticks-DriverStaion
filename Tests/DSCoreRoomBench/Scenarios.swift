// DSCoreRoomBench — 场景（一）：入房、站位、授权与时长、安全门逐项拒绝 Ready，以及一局的公共流程与基础对局。
//
// 每一局都走真实链路：实例 ↔ 自己的模拟器（UDP / TCP），实例 ↔ 房主（TCP 房间帧 + UDP 发现）。
// 需要制造的门禁失效分两类，证据里分开记：
//   • 真机制——停掉模拟器、心跳线程停打、监听状态上报变化、中继断链。这些都是真实事件，桥接层当场处置；
//   • 竞态注入——setRoomGateOverrideForTest 是 CoreBridge 现成的测试钩子，用来把门禁失效放在「最后一个事件之后、
//     推进点之前」的那个缝里，验 startRefused / teleopRefused（见 FaultScenarios.swift）。真实事件到不了这个缝：
//     它们一来桥接层就先中止了。
import Foundation
import DSCore
import DSCoreFFI
#if canImport(CoreGraphics)
import CoreGraphics
#endif

extension BenchRun {
    func scenarios() throws {
        try scenarioJoin()
        scenarioStations()
        scenarioGrants()
        try scenarioReadyGate()
        scenarioArmedReadonly()
        try scenarioMatches()
        scenarioKick()
        try scenarioGateLoss()
        try scenarioLinkBreak()
        try scenarioHostExit()
    }

    var host: InstanceHandle { instance("H") }
    var memberA: InstanceHandle { instance("A") }
    var memberB: InstanceHandle { instance("B") }
    var memberC: InstanceHandle { instance("C") }

    /// 房主权威快照里按显示名找成员。
    func member(named name: String) -> [String: Any]? {
        let members = benchPath(host.status(), "room.snapshot.members") as? [[String: Any]] ?? []
        return members.first { ($0["name"] as? String) == name }
    }

    func memberID(_ name: String) -> Int { (member(named: name)?["id"] as? NSNumber)?.intValue ?? 0 }

    func runState(_ handle: InstanceHandle) -> String { benchText(handle.status(), "room.run.state") ?? "?" }
    func runReason(_ handle: InstanceHandle) -> String { benchText(handle.status(), "room.run.reason") ?? "nil" }
    func isEnabled(_ handle: InstanceHandle) -> Bool { benchFlag(handle.status(), "enabled") }

    func waitSchedule(auto: Int, transition: Int, teleop: Int, timeout: TimeInterval = 4) -> Bool {
        benchWait(timeout: timeout) {
            self.order.allSatisfy { identifier in
                let schedule = benchPath(self.instance(identifier).status(), "room.snapshot.schedule") as? [String: Any] ?? [:]
                return benchNumber(schedule, "autoSeconds") == auto && benchNumber(schedule, "transitionSeconds") == transition
                    && benchNumber(schedule, "teleopSeconds") == teleop
            }
        }
    }

    /// 本驱动拉起的进程有没有谁在屏幕上有窗口（macOS）。没有窗口，落屏规则就无从谈起。
    func verifyNoVisibleWindows(_ item: String, _ moment: String) {
        #if canImport(CoreGraphics) && os(macOS)
        let pids = Set(order.flatMap { [Int(instance($0).pid), Int(sims[$0]?.pid ?? 0)] }.filter { $0 > 0 })
        let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        let visible = windows.filter { window in
            guard let owner = (window[kCGWindowOwnerPID as String] as? NSNumber)?.intValue else { return false }
            return pids.contains(owner)
        }
        check(item, "\(moment)：本驱动拉起的 \(pids.count) 个进程没有一个在屏幕上有窗口（无可见窗口，全程不发声：桥接层与模拟器没有音频输出）",
              !pids.isEmpty && visible.isEmpty, "有 \(visible.count) 个在屏窗口属于本驱动的进程")
        #else
        unverified(item, "\(moment)：本驱动的进程没有屏幕窗口", "这个平台没有 CGWindowList")
        #endif
    }

    // MARK: 2P-1.4 凭码发现与手填地址入房

    private func scenarioJoin() throws {
        begin("2P-1.4", "凭码发现与手填地址入房")
        let a = memberA
        let b = memberB
        let c = memberC

        let created = host.room("host_create", ["hostName": "Red 1", "loopback": true, "port": Int(roomPort)])
        roomCode = created["roomCode"] as? String ?? ""
        let hosted = created["room"] as? [String: Any] ?? [:]
        check("2P-1.4", "建房成功：房间端口 \(roomPort)（TCP 与 UDP 同号，只绑回环）",
              (created["ok"] as? Bool) == true && (created["roomPort"] as? NSNumber)?.intValue == Int(roomPort)
                  && benchText(hosted, "binding.kind") == "loopback" && benchNumber(hosted, "port") == Int(roomPort),
              "\(created["code"] ?? "ok") binding=\(benchText(hosted, "binding.kind") ?? "nil") port=\(benchNumber(hosted, "port") ?? -1)")
        check("2P-1.4", "测试注入的房间码「\(roomCode)」是 6 位 ASCII 数字的字符串，前导零保留",
              roomCode.count == 6 && roomCode.utf8.allSatisfy { (0x30...0x39).contains($0) } && roomCode.hasPrefix("0"), "实际：\(roomCode)")
        let hostingRoom = benchPath(host.status(), "room") as? [String: Any] ?? [:]
        check("2P-1.4", "房主：role = host、stage = hosting，50 Hz 状态里房间码原样带着前导零",
              benchText(hostingRoom, "role") == "host" && benchText(hostingRoom, "stage") == "hosting"
                  && benchText(hostingRoom, "roomCode") == roomCode && benchNumber(hostingRoom, "port") == Int(roomPort),
              "\(hostingRoom["role"] ?? "nil") / \(hostingRoom["stage"] ?? "nil") / \(hostingRoom["roomCode"] ?? "nil")")
        let again = host.room("host_create", ["hostName": "Red 1", "loopback": true, "port": Int(roomPort)])
        check("2P-1.1", "同一实例重复建房被拒：alreadyHosting", again["code"] as? String == "alreadyHosting", "\(again["code"] ?? "ok")")
        let clash = a.room("host_create", ["hostName": "Blue 1", "loopback": true, "port": Int(roomPort)])
        check("2P-1.1", "别的实例绑同一个房间端口被拒：bindFailed（端口互斥，不抢占）", clash["code"] as? String == "bindFailed", "\(clash["code"] ?? "ok")")
        check("2P-1.1", "被拒的那次绑定没有影响房主：房主仍在建房", benchText(benchPath(host.status(), "room") ?? [:], "role") == "host", "")
        verifyPlannedPortsBound([roomPort], what: "房间端口（TCP 监听与 UDP 发现应答）", evidence: "sockets-room-port.txt")

        // 不在房间里的实例：Ready 与房主命令都被拒
        expectReadyRefusal("2P-1.7", c, "不在房间里", "notInRoom")
        for operation in ["start_match", "abort_match", "return_to_lobby", "close_room"] {
            let reply = c.room(operation)
            check("2P-1.5", "非房主调用 \(operation) 被拒：notHosting", reply["code"] as? String == "notHosting", "\(reply["code"] ?? "ok")")
        }
        // 房间码不对：凭地址也入不了房。入房请求发出去之后才由房主裁决，命令本身回 ok；拒绝经事件环与 lastError 回来。
        let other = roomCode == "000000" ? "999999" : "000000"
        let wrongCode = c.room("join", ["roomCode": other, "name": "Blue 3", "hostAddress": "127.0.0.1", "port": Int(roomPort), "loopback": true])
        let refused = c.wait(timeout: 6) {
            benchText($0, "room.lastError.operation") == "join" && benchText($0, "room.lastError.code") == "roomNotFound"
        }
        let cAfter = c.status()
        check("2P-1.4", "房间码不对（\(other)）手填地址也入不了房：房主拒绝 roomNotFound，C 留在房间外",
              (wrongCode["ok"] as? Bool) == true && refused && benchText(cAfter, "room.role") == "none",
              "命令回复=\(wrongCode["code"] ?? "ok") lastError=\(benchPath(cAfter, "room.lastError") ?? "nil") role=\(benchText(cAfter, "room.role") ?? "nil")")
        check("2P-1.4", "入房失败后房主名单里没有「Blue 3」", member(named: "Blue 3") == nil, "\(member(named: "Blue 3") ?? [:])")

        // A：整数写法、去掉前导零的写法都不是合法房间码
        let numeric = a.room("join", ["roomCode": Int(roomCode) ?? 0, "name": "Blue 1", "hostAddress": "127.0.0.1", "port": Int(roomPort), "loopback": true])
        check("2P-1.4", "房间码写成整数（\(Int(roomCode) ?? 0)）被拒：invalidRoomCode", numeric["code"] as? String == "invalidRoomCode", "\(numeric["code"] ?? "ok")")
        let dropped = a.room("discovery_start", ["roomCode": String(roomCode.dropFirst()), "port": Int(roomPort), "loopback": true])
        check("2P-1.4", "去掉前导零的 5 位码被拒：invalidRoomCode", dropped["code"] as? String == "invalidRoomCode", "\(dropped["code"] ?? "ok")")

        // A：拿别人的房间码探不出这间房
        let foreign = a.room("discovery_start", ["roomCode": other, "port": Int(roomPort), "loopback": true])
        if (foreign["ok"] as? Bool) == true {
            Thread.sleep(forTimeInterval: 2.2)
            let hits = benchPath(a.status(), "room.discovery.hits") as? [[String: Any]] ?? []
            check("2P-1.4", "拿别人的房间码（\(other)）探不出这间房：应答端不回应", hits.isEmpty, "命中：\(hits)")
            _ = a.room("discovery_cancel")
        }

        // A：凭 6 位房间码发现房主，再凭发现结果入房（不填地址）
        let issued = benchNowNS()
        let searched = a.room("discovery_start", ["roomCode": roomCode, "port": Int(roomPort), "loopback": true])
        var hitAt: UInt64 = 0
        var hit: [String: Any] = [:]
        let found = (searched["ok"] as? Bool) == true && benchWait(timeout: 5) {
            let hits = benchPath(a.status(), "room.discovery.hits") as? [[String: Any]] ?? []
            guard let first = hits.first(where: { ($0["roomCode"] as? String) == self.roomCode }) else { return false }
            if hitAt == 0 {
                hitAt = benchNowNS()
                hit = first
            }
            return true
        }
        check("2P-1.4", "A 凭带前导零的房间码 \(roomCode) 经 UDP 发现房主：\(hit["address"] ?? "?"):\(hit["port"] ?? "?")，名「\(hit["hostName"] ?? "?")」，编排器发起后 \(Int((hitAt &- issued) / 1_000_000)) ms 观察到命中",
              found && (hit["address"] as? String) == "127.0.0.1" && (hit["port"] as? NSNumber)?.intValue == Int(roomPort)
                  && (hit["hostName"] as? String) == "Red 1",
              "hits=\(benchPath(a.status(), "room.discovery.hits") ?? "nil")")
        _ = a.room("discovery_cancel")
        let joined = a.room("join", ["roomCode": roomCode, "name": "Blue 1", "loopback": true])
        let aIn = (joined["ok"] as? Bool) == true && a.wait(timeout: 5) { benchText($0, "room.stage") == "inRoom" }
        let aRoom = benchPath(a.status(), "room") as? [String: Any] ?? [:]
        check("2P-1.4", "A 凭发现结果入房：成员号 \(benchNumber(aRoom, "memberID") ?? 0)，房间链路 \(benchText(aRoom, "link") ?? "?")",
              aIn && benchText(aRoom, "link") == "connected" && benchText(aRoom, "roomCode") == roomCode
                  && benchText(aRoom, "hostAddress") == "127.0.0.1" && benchText(aRoom, "hostName") == "Red 1",
              "stage=\(aRoom["stage"] ?? "nil") link=\(aRoom["link"] ?? "nil") code=\(joined["code"] ?? "ok")")

        // B：绕过发现，手填房主 IPv4 与端口
        let noSource = b.room("join", ["roomCode": roomCode, "name": "Blue 2", "loopback": true])
        check("2P-1.4", "既没发现、也没填地址：hostNotFound，不猜", noSource["code"] as? String == "hostNotFound", "\(noSource["code"] ?? "ok")")
        let named = b.room("join", ["roomCode": roomCode, "name": "Blue 2", "hostAddress": "localhost", "port": Int(roomPort), "loopback": true])
        check("2P-1.4", "房主地址只认 IPv4 点分字面量（localhost 被拒）：invalidAddress", named["code"] as? String == "invalidAddress", "\(named["code"] ?? "ok")")
        let noPort = b.room("join", ["roomCode": roomCode, "name": "Blue 2", "hostAddress": "127.0.0.1", "loopback": true])
        check("2P-1.4", "填了地址却没给端口（本驱动的回环配置默认端口是 0）：invalidArgument", noPort["code"] as? String == "invalidArgument", "\(noPort["code"] ?? "ok")")
        let manual = b.room("join", ["roomCode": roomCode, "name": "Blue 2", "hostAddress": "127.0.0.1", "port": Int(roomPort), "loopback": true])
        let bIn = (manual["ok"] as? Bool) == true && b.wait(timeout: 5) { benchText($0, "room.stage") == "inRoom" }
        let bRoom = benchPath(b.status(), "room") as? [String: Any] ?? [:]
        check("2P-1.4", "B 手填房主地址 127.0.0.1:\(roomPort) 入房（没跑发现）：成员号 \(benchNumber(bRoom, "memberID") ?? 0)，链路 \(benchText(bRoom, "link") ?? "?")",
              bIn && benchText(bRoom, "link") == "connected" && bRoom["discovery"] == nil && benchText(bRoom, "roomCode") == roomCode,
              "stage=\(bRoom["stage"] ?? "nil") code=\(manual["code"] ?? "ok")")
        let cJoined = c.room("join", ["roomCode": roomCode, "name": "Blue 3", "hostAddress": "127.0.0.1", "port": Int(roomPort), "loopback": true])
        _ = c.wait(timeout: 5) { benchText($0, "room.stage") == "inRoom" }
        check("2P-1.4", "C 手填地址入房", (cJoined["ok"] as? Bool) == true
              && benchText(benchPath(c.status(), "room") ?? [:], "link") == "connected", "\(cJoined["code"] ?? "ok")")

        // 全房间视图与 TCP 链路的独立证据
        let members = benchPath(host.status(), "room.snapshot.members") as? [[String: Any]] ?? []
        check("2P-1.4", "房主权威快照：\(members.count) 名成员，全部在线", members.count == 4
              && members.allSatisfy { ($0["isConnected"] as? Bool) == true },
              "\(members.map { "\($0["name"] ?? "?")=\($0["isConnected"] ?? "?")" })")
        for identifier in order {
            check("2P-1.4", "\(identifier) 的 50 Hz 状态里房间码是字符串「\(roomCode)」",
                  benchText(instance(identifier).status(), "room.roomCode") == roomCode, "")
        }
        if let sockets = BenchRun.capture(executable: "/usr/sbin/lsof", arguments: ["-nP", "-a", "-iTCP:\(roomPort)"]) {
            FileManager.default.createFile(atPath: options.out + "/sockets-room-tcp.txt", contents: Data(sockets.utf8))
            // 房主侧每个成员一条被接受的连接，成员侧各一条：3 名成员共 6 个端点
            let established = sockets.split(separator: "\n").filter { $0.contains("ESTABLISHED") }.count
            check("2P-1.4", "lsof：房间端口 \(roomPort) 上已建立的 TCP 端点 \(established) 个（3 名成员 × 两端）", established == 6, sockets)
        } else {
            unverified("2P-1.4", "用 lsof 读回房间 TCP 链路", "本机没有 lsof")
        }
    }

    // MARK: 2P-1.5 站位

    private func scenarioStations() {
        begin("2P-1.5", "自动站位与房主改站位")
        let expected = ["H": 0, "A": 1, "B": 2, "C": 3]
        for identifier in order {
            let local = benchPath(instance(identifier).status(), "room.local") as? [String: Any] ?? [:]
            check("2P-1.5", "\(identifier) 自动分到站位 \(benchNumber(local, "station") ?? -1)（房主 red1，成员依次取首个空位；期望 \(expected[identifier]!)）",
                  benchNumber(local, "station") == expected[identifier], "\(local)")
        }
        check("2P-1.5", "开赛之前本机站位不动：A 的 alliance 仍是 0", benchNumber(memberA.status(), "alliance") == 0, "")
        let moved = host.room("assign_station", ["memberID": memberID("Blue 1"), "station": 4])
        let stationSeen = memberA.wait(timeout: 3) { benchNumber(benchPath($0, "room.local") ?? [:], "station") == 4 }
        check("2P-1.5", "房主把 A 改到 blue2（4），A 的房间站位随之变化", (moved["ok"] as? Bool) == true && stationSeen, "\(moved["code"] ?? "ok")")
        check("2P-1.5", "改了房间站位，A 本机 alliance 仍是 0（开赛那一刻才同步）", benchNumber(memberA.status(), "alliance") == 0, "")
        let occupied = host.room("assign_station", ["memberID": memberID("Blue 2"), "station": 4])
        check("2P-1.5", "占用站位被拒：stationOccupied", occupied["code"] as? String == "stationOccupied", "\(occupied["code"] ?? "ok")")
        let hostSeat = host.room("assign_station", ["memberID": memberID("Blue 3"), "station": 0])
        check("2P-1.5", "房主自己的站位同样占用：stationOccupied", hostSeat["code"] as? String == "stationOccupied", "\(hostSeat["code"] ?? "ok")")
        let invalid = host.room("assign_station", ["memberID": memberID("Blue 3"), "station": 6])
        check("2P-1.5", "站位 6 不合法：invalidStation", invalid["code"] as? String == "invalidStation", "\(invalid["code"] ?? "ok")")
        let unknown = host.room("assign_station", ["memberID": 99, "station": 5])
        check("2P-1.5", "没有这个成员：unknownMember", unknown["code"] as? String == "unknownMember", "\(unknown["code"] ?? "ok")")
        let forbidden = memberA.room("assign_station", ["memberID": memberID("Blue 2"), "station": 1])
        check("2P-1.5", "成员改不了站位：notHosting", forbidden["code"] as? String == "notHosting", "\(forbidden["code"] ?? "ok")")
        let stations = (benchPath(host.status(), "room.snapshot.members") as? [[String: Any]] ?? []).map { ($0["station"] as? NSNumber)?.intValue ?? -1 }
        check("2P-1.5", "全房站位互不重复：\(stations.sorted())", Set(stations).count == stations.count && stations.allSatisfy { (0...5).contains($0) }, "\(stations)")
    }

    // MARK: 2P-1.6 授权与时长

    private func scenarioGrants() {
        begin("2P-1.6", "逐阶段授权与时长")
        let a = memberA
        let b = memberB
        check("2P-1.6", "默认时间表 15 / 3 / 135 秒，四台一致", waitSchedule(auto: 15, transition: 3, teleop: 135), "")
        let denied = a.room("set_duration", ["phase": 0, "seconds": 6])
        check("2P-1.6", "没授权的成员改时长被拒：notEditable", denied["code"] as? String == "notEditable", "\(denied["code"] ?? "ok")")
        let grant = host.room("set_edit_grant", ["memberID": memberID("Blue 1"), "phase": 0, "allowed": true])
        let granted = a.wait(timeout: 3) {
            let edit = benchPath($0, "room.edit") as? [String: Any] ?? [:]
            return (edit["auto"] as? Bool) == true && (edit["transition"] as? Bool) == false && (edit["teleop"] as? Bool) == false
        }
        check("2P-1.6", "房主把 Auto 时长授权给 A：A 只看到 auto 一段可改", (grant["ok"] as? Bool) == true && granted, "\(grant["code"] ?? "ok")")
        let edited = a.room("set_duration", ["phase": 0, "seconds": 6])
        check("2P-1.6", "获授权的 A 改 Auto 为 6 秒：本机检查通过、请求发出", (edited["ok"] as? Bool) == true, "\(edited["code"] ?? "ok")")
        check("2P-1.6", "权威快照确认：四台都读到 6 / 3 / 135", waitSchedule(auto: 6, transition: 3, teleop: 135), "")
        for (phase, name) in [(1, "Transition"), (2, "Teleop")] {
            let reply = a.room("set_duration", ["phase": phase, "seconds": 2])
            check("2P-1.6", "A 没拿到 \(name) 的授权，改不了：notEditable", reply["code"] as? String == "notEditable", "\(reply["code"] ?? "ok")")
        }
        let revoke = host.room("set_edit_grant", ["memberID": memberID("Blue 1"), "phase": 0, "allowed": false])
        let revoked = a.wait(timeout: 3) { (benchPath($0, "room.edit") as? [String: Any] ?? [:])["auto"] as? Bool == false }
        let afterRevoke = a.room("set_duration", ["phase": 0, "seconds": 7])
        check("2P-1.6", "房主撤销授权后 A 又改不了了：notEditable", (revoke["ok"] as? Bool) == true && revoked
              && afterRevoke["code"] as? String == "notEditable", "\(afterRevoke["code"] ?? "ok")")
        let grantB = host.room("set_edit_grant", ["memberID": memberID("Blue 2"), "phase": 2, "allowed": true])
        let grantedB = b.wait(timeout: 3) {
            let edit = benchPath($0, "room.edit") as? [String: Any] ?? [:]
            return (edit["teleop"] as? Bool) == true && (edit["auto"] as? Bool) == false
        }
        let editedB = b.room("set_duration", ["phase": 2, "seconds": 4])
        let bAuto = b.room("set_duration", ["phase": 0, "seconds": 8])
        check("2P-1.6", "房主把 Teleop 授权给 B，B 把 Teleop 改成 4 秒；Auto 仍不可改",
              (grantB["ok"] as? Bool) == true && grantedB && (editedB["ok"] as? Bool) == true && bAuto["code"] as? String == "notEditable",
              "\(grantB["code"] ?? "ok") / \(editedB["code"] ?? "ok") / \(bAuto["code"] ?? "ok")")
        let hostEdit = host.room("set_duration", ["phase": 1, "seconds": 2])
        check("2P-1.6", "房主改 Transition 为 2 秒，四台读到 6 / 2 / 4", (hostEdit["ok"] as? Bool) == true
              && waitSchedule(auto: 6, transition: 2, teleop: 4), "\(hostEdit["code"] ?? "ok")")
        for seconds in [0, 1000] {
            let reply = host.room("set_duration", ["phase": 0, "seconds": seconds])
            check("2P-1.6", "时长 \(seconds) 秒被拒：invalidDuration", reply["code"] as? String == "invalidDuration", "\(reply["code"] ?? "ok")")
        }
        // 非整数秒在本机的解码错误不带字段名，原因码落回 invalidArgument（ADR-0024 的表里两种读法都成立）；
        // 生产界面经 Rust 命令的 i64 参数走不到这里。只要求被拒，实际原因码写进检查名。
        let fraction = host.room("set_duration", ["phase": 0, "seconds": 2.5])
        let fractionCode = fraction["code"] as? String ?? "ok"
        check("2P-1.6", "时长只接受整数（2.5 被拒）：\(fractionCode)", (fraction["ok"] as? Bool) == false
              && ["invalidDuration", "invalidArgument"].contains(fractionCode), "居然被接受了")
        let badPhase = host.room("set_duration", ["phase": 3, "seconds": 5])
        check("2P-1.6", "阶段 3 不合法：invalidPhase", badPhase["code"] as? String == "invalidPhase", "\(badPhase["code"] ?? "ok")")
        check("2P-1.6", "被拒的修改没有生效：四台仍是 6 / 2 / 4", waitSchedule(auto: 6, transition: 2, teleop: 4), "")
        let selfGrant = host.room("set_edit_grant", ["memberID": 1, "phase": 0, "allowed": true])
        check("2P-1.6", "房主不能给自己授权：forbidden", selfGrant["code"] as? String == "forbidden", "\(selfGrant["code"] ?? "ok")")
        let memberGrant = a.room("set_edit_grant", ["memberID": memberID("Blue 3"), "phase": 0, "allowed": true])
        check("2P-1.6", "成员不能授权：notHosting", memberGrant["code"] as? String == "notHosting", "\(memberGrant["code"] ?? "ok")")
        let hostEditAll = benchPath(host.status(), "room.edit") as? [String: Any] ?? [:]
        check("2P-1.6", "房主三段都能改", (hostEditAll["auto"] as? Bool) == true && (hostEditAll["transition"] as? Bool) == true
              && (hostEditAll["teleop"] as? Bool) == true, "\(hostEditAll)")
    }

    // MARK: 2P-1.7 本地安全门逐项拒绝 Ready

    func expectReadyRefusal(_ item: String, _ handle: InstanceHandle, _ label: String, _ code: String) {
        let reply = handle.room("set_ready", ["ready": true])
        let room = reply["room"] as? [String: Any] ?? [:]
        check(item, "\(handle.identifier)：\(label)时 Ready 被后端拒绝，原因码 \(code)", (reply["ok"] as? Bool) == false
              && reply["code"] as? String == code && benchFlag(room, "ready.consent") == false
              && benchFlag(room, "ready.canReady") == false && benchText(room, "ready.refusal") == code,
              "ok=\(reply["ok"] ?? "nil") code=\(reply["code"] ?? "nil") consent=\(benchFlag(room, "ready.consent")) refusal=\(benchText(room, "ready.refusal") ?? "nil")")
    }

    private func scenarioReadyGate() throws {
        begin("2P-1.7", "本地安全门逐项拒绝 Ready")
        let a = memberA
        let c = memberC
        // ① 未连接：停掉 C 的模拟器
        stopSimulator("C")
        let lost = c.wait(timeout: 5) { benchText($0, "commState") != "connected" }
        check("2P-1.7", "C：模拟器停掉后 C 掉线", lost, "commState=\(benchText(c.status(), "commState") ?? "nil")")
        expectReadyRefusal("2P-1.7", c, "未连接", "notConnected")
        try startSimulator("C")
        check("2P-1.7", "C：模拟器回来后 C 重新连上，canReady 恢复", c.wait(timeout: 8) { benchFlag($0, "room.ready.canReady") }, "")
        // ② 远端急停：本机急停位被模拟器锁存并回传（真实回环）
        _ = c.call(["cmd": "estop"])
        let echoed = c.wait(timeout: 3) { benchPath($0, "robot.estop") as? Bool == true }
        check("2P-1.7", "C：本机急停后模拟器回传急停位（线上真实往返）", echoed, "robot.estop=\(benchPath(c.status(), "robot.estop") ?? "nil")")
        expectReadyRefusal("2P-1.7", c, "机器人回传急停", "remoteEstop")
        // ③ 本地急停：模拟器停掉，再注入一条 estop = 0 的应答，门禁看到的上一项才是本地锁存
        stopSimulator("C")
        _ = c.wait(timeout: 5) { benchText($0, "commState") != "connected" }
        _ = c.call(["cmd": "injectResponse", "estop": false])
        _ = c.wait(timeout: 2) { benchPath($0, "robot.estop") as? Bool == false }
        expectReadyRefusal("2P-1.7", c, "本地急停锁存", "estopLatched")
        _ = c.call(["cmd": "clearEstop"])
        try startSimulator("C")
        _ = c.wait(timeout: 8) { benchText($0, "commState") == "connected" }
        check("2P-1.7", "C：复位急停、模拟器回来后 canReady 恢复", c.wait(timeout: 3) { benchFlag($0, "room.ready.canReady") }
              && !benchFlag(c.status(), "estopLatched"), "")
        // ④ UI 心跳异常：停打心跳，看门狗触发
        _ = c.call(["cmd": "beat", "pause": true])
        let tripped = c.wait(timeout: 3) { benchFlag($0, "watchdogTripped") }
        check("2P-1.7", "C：心跳停打后看门狗触发", tripped, "")
        expectReadyRefusal("2P-1.7", c, "UI 心跳看门狗触发", "watchdogUnhealthy")
        _ = c.call(["cmd": "beat", "pause": false])
        let recovered = c.wait(timeout: 3) { !benchFlag($0, "watchdogTripped") && benchFlag($0, "room.ready.canReady") }
        check("2P-1.7", "C：心跳恢复后看门狗恢复、canReady 回来，但不会自己变成 Ready", recovered && !benchFlag(c.status(), "room.ready.consent"), "")
        // ⑤ 全局停机未就绪：A 走生产门禁，把监听状态报成缺权限
        _ = a.call(["cmd": "globalStop", "state": "permissionRequired"])
        check("2P-1.7", "A：全局停机监听报成未就绪后 stopGateExempt 仍是 false（不走豁免）",
              !benchFlag(a.status(), "stopGateExempt") && !benchFlag(a.status(), "globalStopReady"), "")
        expectReadyRefusal("2P-1.7", a, "全局停机监听未就绪", "globalStopUnavailable")
        _ = a.call(["cmd": "globalStop", "state": "ready"])
        check("2P-1.7", "A：监听恢复就绪后 canReady 回来", a.wait(timeout: 3) { benchFlag($0, "room.ready.canReady") }, "")
        // ⑥ 已使能：大厅里没 Ready 时允许手动使能，此时 Ready 被拒
        _ = a.call(["cmd": "control", "enabled": true, "mode": 0, "alliance": benchNumber(a.status(), "alliance") ?? 0])
        check("2P-1.7", "A：大厅里未 Ready 时手动使能成功", a.wait(timeout: 2) { benchFlag($0, "enabled") }, "")
        expectReadyRefusal("2P-1.7", a, "机器人已使能", "enabled")
        _ = a.call(["cmd": "disable"])
        check("2P-1.7", "A：手动失能", a.wait(timeout: 2) { !benchFlag($0, "enabled") }, "")
        // ⑦ 单机 Practice 占用：先起一段倒计时（Auto 前延迟），机器人还没使能
        let practice = a.call(["cmd": "practiceStart", "config": ["autoTime": 5, "teleopTime": 10, "delayTime": 1, "startDelay": 8]])
        let practicing = (practice?["ok"] as? Bool) == true
            && a.wait(timeout: 2) { benchPath($0, "practice.active") as? Bool == true && !benchFlag($0, "enabled") }
        check("2P-1.7", "A：单机 Practice 的 Auto 前延迟阶段，Practice 进行中且机器人未使能", practicing, "\(practice?["result"] ?? "nil")")
        expectReadyRefusal("2P-1.7", a, "单机 Practice 进行中", "practiceActive")
        _ = a.call(["cmd": "practiceStop"])
        check("2P-1.7", "A：停止 Practice 后 canReady 回来", a.wait(timeout: 3) { benchFlag($0, "room.ready.canReady") }, "")
        // ⑧ Ready 之后控制权交给联机时间表：手动使能与单机 Practice 都被拒 roomReady
        let ready = a.room("set_ready", ["ready": true])
        _ = a.call(["cmd": "control", "enabled": true, "mode": 0, "alliance": benchNumber(a.status(), "alliance") ?? 0])
        _ = a.call(["cmd": "practiceStart", "config": ["autoTime": 5, "teleopTime": 10, "delayTime": 1, "startDelay": 8]])
        let readyView = a.status()
        check("2P-1.7", "A Ready 之后：手动使能被拒（enableRefusal = roomReady）、Practice 被拒（practiceRefusal = roomReady），机器人未使能",
              (ready["ok"] as? Bool) == true && benchText(readyView, "enableRefusal") == "roomReady"
                  && benchText(readyView, "practiceRefusal") == "roomReady" && !benchFlag(readyView, "enabled")
                  && !benchFlag(readyView, "practice.active"),
              "enableRefusal=\(benchText(readyView, "enableRefusal") ?? "nil") practiceRefusal=\(benchText(readyView, "practiceRefusal") ?? "nil")")
        let cancel = a.room("set_ready", ["ready": false])
        check("2P-1.7", "A 取消 Ready：手动使能的拒绝原因消失", (cancel["ok"] as? Bool) == true
              && a.wait(timeout: 2) { benchText($0, "enableRefusal") != "roomReady" }, "")
    }

    // MARK: 2P-1.5 / 2P-1.6 / 2P-1.7 离开大厅之后：时间表、站位、授权都只读

    /// 房间一离开大厅（武装、进行中），时间表、站位、授权都只读，没 Ready 的实例此时也 Ready 不了。
    /// 这些命令都会被拒，所以单独成一局：别的局在武装期不向房主发任何会被拒的命令。
    func scenarioArmedReadonly() {
        playMatch("readonly-armed", item: "2P-1.6", participants: ["H", "A", "B"], auto: 4, transition: 2, teleop: 4,
                  hooks: Hooks(afterArmed: { startIn in self.checkReadonlyWhileArmed("readonly-armed", startIn: startIn) }))
    }

    func checkReadonlyWhileArmed(_ label: String, startIn: Double) {
        for identifier in ["H", "A", "B"] {
            let reply = instance(identifier).room("set_duration", ["phase": 0, "seconds": 9])
            // 房主在大厅之外改时长报 notEditable；成员在发给房主之前先按已采纳的权威快照挡下，报 notInLobby
            let expected = identifier == "H" ? "notEditable" : "notInLobby"
            check("2P-1.6", "\(label)：离开大厅后 \(identifier) 改时长被拒：\(expected)", reply["code"] as? String == expected, "\(reply["code"] ?? "ok")")
        }
        check("2P-1.6", "\(label)：时间表没被改动（四台仍是 4 / 2 / 4）", waitSchedule(auto: 4, transition: 2, teleop: 4), "")
        let target = memberID("Blue 3")
        // #284：房主自己发的命令被引擎拒绝，拒绝的是那条命令本身，不该动房主自己的 Ready 同意。
        // 这两条命令在真实界面上武装期都发得出来（站位下拉框与授权复选框在 hosting 阶段一直可用）。
        let grantLocked = host.room("set_edit_grant", ["memberID": target, "phase": 0, "allowed": true])
        check("2P-1.6", "\(label)：离开大厅后房主授不了权：notInLobby", grantLocked["code"] as? String == "notInLobby", "\(grantLocked["code"] ?? "ok")")
        let memberGrantLocked = memberA.room("set_edit_grant", ["memberID": target, "phase": 0, "allowed": true])
        check("2P-1.6", "\(label)：离开大厅后成员也授不了权：notHosting", memberGrantLocked["code"] as? String == "notHosting", "\(memberGrantLocked["code"] ?? "ok")")
        let stationLocked = host.room("assign_station", ["memberID": target, "station": 5])
        check("2P-1.5", "\(label)：离开大厅后房主改站位被拒：notInLobby", stationLocked["code"] as? String == "notInLobby", "\(stationLocked["code"] ?? "ok")")
        let memberStationLocked = memberA.room("assign_station", ["memberID": target, "station": 5])
        check("2P-1.5", "\(label)：离开大厅后成员改站位被拒：notHosting", memberStationLocked["code"] as? String == "notHosting", "\(memberStationLocked["code"] ?? "ok")")
        check("2P-1.5", "\(label)：C 的房间站位没变（仍是 3）", benchNumber(benchPath(memberC.status(), "room.local") ?? [:], "station") == 3, "")
        let hostView = host.status()
        let hostRoom = benchPath(hostView, "room") as? [String: Any] ?? [:]
        let withdrawn = (hostRoom["events"] as? [[String: Any]] ?? []).filter { ($0["kind"] as? String) == "readyWithdrawn" }
        check("2P-1.6", "\(label)：房主改授权、改站位被拒之后，自己的 Ready 同意仍在、局次仍是武装，没有 readyWithdrawn 事件（#284；倒数 \(String(format: "%.1f", startIn)) 秒）",
              benchFlag(hostRoom, "ready.consent") && benchText(hostRoom, "run.state") == "armed" && withdrawn.isEmpty,
              "consent=\(benchFlag(hostRoom, "ready.consent")) run=\(benchText(hostRoom, "run.state") ?? "nil") readyWithdrawn=\(withdrawn.map { "\($0["value"] ?? "")" })")
        // 房间前置状态先于比赛状态：没 Ready 的成员武装中 Ready 报的是 notInLobby（ADR-0024 的原因码顺序）
        expectReadyRefusal("2P-1.7", memberC, "\(label) 武装中（房间已离开大厅）", "notInLobby")
    }

    // MARK: 一局的公共流程

    struct Hooks {
        /// 武装之后（参数：房主此刻的 startIn）。别的局不要在这个钩子里向房主发会被拒的命令，那类检查单独成一局。
        var afterArmed: ((Double) -> Void)?
        /// 起跑前 0.3 秒内。
        var beforeStart: (() -> Void)?
        /// 统一开赛时刻之后 0.25 秒（参数：统一开赛时刻，房主权威时间线）。
        var duringAuto: ((UInt64) -> Void)?
        /// Teleop 边界前约 1 秒。
        var beforeTeleop: (() -> Void)?
        /// Teleop 边界后约 0.7 秒。
        var duringTeleop: (() -> Void)?
        /// 房主发出这一局开赛命令之前。只给负对照用（把一个使能包塞进上一段零使能窗口原先漏检的那几十毫秒里）；正常联测里它什么也不做。
        var beforeStartCommand: (() -> Void)?
        /// 这局里故意在起跑前拦下的参赛实例（门禁失效、起跑被拒）。它们不该起跑，不计入「全部起跑」，各有专门的断言。
        var expectedNotStarting: [String] = []
    }

    /// 把一局从改时间表、Ready、开赛走到 Auto 起跑与 Teleop 再使能；`hooks` 在对应时刻调用。返回这一局的记录。
    @discardableResult
    func armMatch(_ label: String, item: String, participants: [String], auto: Int, transition: Int, teleop: Int,
                  hooks: Hooks = Hooks()) -> Round? {
        // 负对照的持续型故障只作用在它目标的那一局里；每局开局前撤掉，后面的局照常
        clearNegativeControls()
        note("开局 \(label)：参赛 \(participants.map { instance($0).name }.joined(separator: "、"))，时间表 \(auto) / \(transition) / \(teleop) 秒")
        for (phase, seconds) in [(0, auto), (1, transition), (2, teleop)] {
            let reply = host.room("set_duration", ["phase": phase, "seconds": seconds])
            check(item, "\(label)：房主改时间表 phase \(phase) = \(seconds) 秒", (reply["ok"] as? Bool) == true, "\(reply["code"] ?? "ok")")
        }
        check(item, "\(label)：四台都读到时间表 \(auto) / \(transition) / \(teleop)", waitSchedule(auto: auto, transition: transition, teleop: teleop), "")
        // Ready 之前各台的局次记录与本机站位，武装之后对照：没 Ready 的实例这两样都不该动
        var prior: [String: (state: String, matchID: Int, alliance: Int)] = [:]
        for identifier in order {
            let status = instance(identifier).status()
            prior[identifier] = (benchText(status, "room.run.state") ?? "?",
                                 benchNumber(benchPath(status, "room.run") ?? [:], "matchID") ?? -1,
                                 benchNumber(status, "alliance") ?? -1)
        }
        for identifier in participants {
            let ready = instance(identifier).room("set_ready", ["ready": true])
            check(item, "\(label)：\(identifier) Ready（后端放行，consent 成立）", (ready["ok"] as? Bool) == true
                  && benchFlag(ready["room"] ?? [:], "ready.consent"), "\(ready["code"] ?? "ok")")
        }
        let names = participants.map { instance($0).name }
        let acknowledged = benchWait(timeout: 4) { names.allSatisfy { (self.member(named: $0)?["isReady"] as? Bool) == true } }
        check(item, "\(label)：房主权威快照确认 \(participants.count) 台都已 Ready", acknowledged,
              "\(benchPath(host.status(), "room.snapshot.members") ?? "nil")")
        for identifier in order where !participants.contains(identifier) {
            check("2P-1.7", "\(label)：\(identifier) 没有 Ready", !benchFlag(instance(identifier).status(), "room.ready.consent"), "")
        }
        let canStart = benchPath(host.status(), "room.start") as? [String: Any] ?? [:]
        check(item, "\(label)：房主 canStart = true", (canStart["canStart"] as? Bool) == true, "\(canStart)")
        hooks.beforeStartCommand?()
        var round = Round(label: label, item: item, participants: participants, schedule: (auto, transition, teleop), startedAt: benchNowNS())
        let started = host.room("start_match")
        check(item, "\(label)：房主发起同步开赛", (started["ok"] as? Bool) == true, "\(started["code"] ?? "ok")")
        guard (started["ok"] as? Bool) == true else { return nil }

        // 武装倒数。统一开赛时刻取房主的权威时间线：状态里的 startIn 是房主出状态那一刻算的余量，
        // 加上实例回包时读的钟就是它（同机各进程读同一个单调钟，见 clock-calibration.json）。
        // 不拿编排器轮询「看到使能」的时刻当起点，那个时刻带着轮询延迟。
        //
        // 轮询时顺手记下各台被观察到已武装的时刻（状态回复里的 tDone，不早于它真正被武装的那一刻）：
        // 「之后到下一次武装之前不该有使能包」的事后判定以它为终点（#373）。原先按开赛命令再往前留 50 ms 估，
        // 而武装发生在命令之后，紧挨着武装的那几十毫秒就没被检查过
        var observedArmed: [String: UInt64] = [:]
        let armed = benchWait(timeout: 3) {
            for identifier in participants where observedArmed[identifier] == nil {
                if let reply = self.instance(identifier).call(["cmd": "status"]), (reply["ok"] as? Bool) == true,
                   benchText(reply["result"], "room.run.state") == "armed",
                   let done = (reply["tDone"] as? NSNumber)?.uint64Value {
                    observedArmed[identifier] = done
                    // 负对照：刚观察到它已武装，就往它的记录里追加一个使能包（正常联测里什么也不做）。落在武装之后一两毫秒的倒数段里（#394）
                    self.negativeControl(label, identifier, at: .justArmed)
                }
            }
            return observedArmed.count == participants.count
        }
        round.armedAt = observedArmed
        guard let armedReply = host.call(["cmd": "status"]), let armedDone = (armedReply["tDone"] as? NSNumber)?.uint64Value,
              let armedView = armedReply["result"] as? [String: Any] else { return nil }
        let first = benchDouble(armedView, "room.run.startIn") ?? -1
        let startAt = armedDone &+ UInt64(max(0, first) * 1_000_000_000)
        round.startAt = startAt
        Thread.sleep(forTimeInterval: 0.5)
        let second = benchDouble(host.status(), "room.run.startIn") ?? -1
        check("2P-1.9", "\(label)：\(participants.count) 台全部武装，倒数在走（startIn \(String(format: "%.2f", first)) → \(String(format: "%.2f", second)) 秒）",
              armed && first > 3.5 && first <= 5.05 && second < first && first - second < 1.0, "armed=\(armed) startIn \(first) → \(second)")
        check("2P-1.9", "\(label)：武装期间没有任何一台使能", order.allSatisfy { !self.isEnabled(self.instance($0)) }, "")
        for identifier in order {
            let status = instance(identifier).status()
            let participating = participants.contains(identifier)
            // 没 Ready 的实例：局次记录与武装之前一模一样（中途被中止过的实例停在自己的 aborted 上，不会变回 idle）
            let before = prior[identifier] ?? (state: "?", matchID: -1, alliance: -1)
            let untouched = benchText(status, "room.run.state") == before.state
                && (benchNumber(benchPath(status, "room.run") ?? [:], "matchID") ?? -1) == before.matchID
            check("2P-1.9", "\(label)：\(identifier) \(participating ? "本机局次 armed" : "没 Ready，本机局次记录没动（\(before.state)）")；权威状态 armed，运行态已锁",
                  benchText(status, "room.snapshot.state.kind") == "armed" && benchFlag(status, "room.controlsLocked")
                      && benchFlag(status, "configLocked")
                      && (participating ? benchText(status, "room.run.state") == "armed" : untouched),
                  "run=\(benchText(status, "room.run.state") ?? "nil") snapshot=\(benchText(status, "room.snapshot.state.kind") ?? "nil") controlsLocked=\(benchFlag(status, "room.controlsLocked"))")
        }
        hooks.afterArmed?(second)
        // 负对照：等到倒数正中，往指定参赛实例的记录里追加一个使能包（正常联测里什么也不做）。中点取观察到武装的时刻与统一开赛时刻的中间（#394）
        for identifier in participants {
            negativeControl(label, identifier, at: .midCountdown, waitUntil: observedArmed[identifier].map { ($0 &+ startAt) / 2 })
        }

        // 起跑前的最后一瞬（开赛时刻前 0.3 秒）
        if let beforeStart = hooks.beforeStart {
            while Int64(startAt) - 300_000_000 - Int64(benchNowNS()) > 0 { Thread.sleep(forTimeInterval: 0.002) }
            beforeStart()
        }
        // 统一时刻之后 0.25 秒：全部参赛实例都在 Auto、已使能
        while Int64(startAt) + 250_000_000 - Int64(benchNowNS()) > 0 { Thread.sleep(forTimeInterval: 0.002) }
        let autoBegan = startAt
        let starters = participants.filter { !hooks.expectedNotStarting.contains($0) }
        var inAuto: [String: Bool] = [:]
        for identifier in participants {
            let view = instance(identifier).status()
            inAuto[identifier] = benchText(view, "room.run.state") == "running"
                && benchText(view, "room.run.phase") == "auto" && benchFlag(view, "enabled")
        }
        check("2P-1.9", "\(label)：统一时刻 \(starters.count) 台全部以 Auto 起跑（开赛时刻后 0.25 秒读状态\(hooks.expectedNotStarting.isEmpty ? "" : "；故意拦下的 \(hooks.expectedNotStarting.joined(separator: "、")) 另有断言")）",
              starters.allSatisfy { inAuto[$0] == true },
              participants.map { "\($0)=\(self.runState(self.instance($0)))/\(self.isEnabled(self.instance($0)))" }.joined(separator: " "))
        for identifier in starters {
            let status = instance(identifier).status()
            if inAuto[identifier] == true {
                let station = benchNumber(benchPath(status, "room.local") ?? [:], "station") ?? -1
                check("2P-1.5", "\(label)：起跑时 \(identifier) 的本机站位同步为房间分配值 \(station)，模式为 Autonomous",
                      benchNumber(status, "alliance") == station && benchNumber(status, "mode") == 2,
                      "alliance=\(benchNumber(status, "alliance") ?? -1) station=\(station) mode=\(benchNumber(status, "mode") ?? -1)")
            } else {
                // 没起跑（门禁在最后一瞬失效）：零使能由专门的断言负责，这里只记下它的状态
                note("\(label)：\(identifier) 没起跑 —— run=\(benchText(status, "room.run.state") ?? "nil") reason=\(benchText(status, "room.run.reason") ?? "nil") enabled=\(benchFlag(status, "enabled"))")
            }
        }
        for identifier in hooks.expectedNotStarting {
            note("\(label)：\(identifier) 按设计没起跑 —— run=\(self.runState(self.instance(identifier))) reason=\(self.runReason(self.instance(identifier)))")
        }
        for identifier in order where !participants.contains(identifier) {
            let status = instance(identifier).status()
            let before = prior[identifier]?.alliance ?? -1
            check("2P-1.9", "\(label)：\(identifier) 没参赛，起跑时仍未使能、本机站位没动（alliance 仍是 \(before)）",
                  !benchFlag(status, "enabled") && benchNumber(status, "alliance") == before, "")
        }
        hooks.duringAuto?(autoBegan)

        // Teleop 边界（按房主的权威时间线算）
        let boundary = Int64(autoBegan) + Int64(Double(auto + transition) * 1_000_000_000)
        if let beforeTeleop = hooks.beforeTeleop {
            while boundary - 1_000_000_000 - Int64(benchNowNS()) > 0 { Thread.sleep(forTimeInterval: 0.005) }
            beforeTeleop()
        }
        while boundary + 700_000_000 - Int64(benchNowNS()) > 0 { Thread.sleep(forTimeInterval: 0.005) }
        // 局次仍在进行的实例应在过渡段结束后以 Teleop 再使能。中途被本机停机或门禁拦下的（局次已中止）与整局已经收尾的
        // 不会再使能，不在这里查——它们各有专门的零使能断言。
        for identifier in participants {
            let view = instance(identifier).status()
            guard benchText(view, "room.run.state") == "running" else { continue }
            check("2P-1.9", "\(label)：\(identifier) 过渡段结束后以 Teleop 再使能（phase = \(benchText(view, "room.run.phase") ?? "?")）",
                  benchText(view, "room.run.phase") == "teleop" && benchFlag(view, "enabled") && benchNumber(view, "mode") == 0,
                  "phase=\(benchText(view, "room.run.phase") ?? "nil") enabled=\(benchFlag(view, "enabled")) mode=\(benchNumber(view, "mode") ?? -1)")
        }
        hooks.duringTeleop?()
        rounds.append(round)
        // 每个参赛实例登记一段「武装之后到统一开赛之前」的倒数段零使能断言，和其他窗口一样收尾之后统一判（#394）。
        // 武装时刻没观察到的实例照样登记：那一段到时记未验证，不悄悄少一条
        for identifier in participants {
            zeroEnableWindows.append(ZeroEnableWindow(label: label, item: "2P-1.9", what: "武装之后到统一开赛之前的倒数段", instance: identifier, after: .armed))
        }
        roundLog?.write(["label": label, "item": item, "participants": participants, "tStartCommand": NSNumber(value: round.startedAt),
                         "tStartAt": NSNumber(value: startAt), "tAutoBegan": NSNumber(value: autoBegan), "auto": NSNumber(value: auto),
                         "transition": NSNumber(value: transition), "teleop": NSNumber(value: teleop),
                         // 各台被观察到已武装的时刻：事后「之后到下一次武装之前不该有使能包」的窗口以它为终点（#373）
                         "tArmed": round.armedAt.mapValues { NSNumber(value: $0) }])
        return round
    }

    /// 等一局收场，再由房主返回大厅。
    func finishMatch(_ label: String, participants: [String], auto: Int, transition: Int, teleop: Int,
                     expectEndReason: String = "completed", completesNaturally: Bool = true, backToIdle: [String] = []) {
        let item = rounds.last(where: { $0.label == label })?.item ?? "2P-1.9"
        let budget = Double(auto + transition + teleop) + 8
        let ended = benchWait(timeout: budget) {
            self.order.allSatisfy { benchText(self.instance($0).status(), "room.snapshot.state.kind") == "finished" }
        }
        if let index = rounds.lastIndex(where: { $0.label == label }) {
            rounds[index].endedAt = benchNowNS()
            rounds[index].completesNaturally = completesNaturally
        }
        check(item, "\(label)：时间表走完，权威状态 finished（结束原因 \(expectEndReason)）", ended
              && order.allSatisfy { benchText(self.instance($0).status(), "room.snapshot.state.endReason") == expectEndReason },
              order.map { "\($0)=\(benchText(self.instance($0).status(), "room.snapshot.state.kind") ?? "?")/\(benchText(self.instance($0).status(), "room.snapshot.state.endReason") ?? "?")" }.joined(separator: " "))
        check(item, "\(label)：收场时没有任何一台使能", order.allSatisfy { !self.isEnabled(self.instance($0)) }, "")
        for identifier in participants {
            // 中途被移出又重新入房的实例：局次记录随重新入房从头数，收场时是 idle
            let expected = backToIdle.contains(identifier) ? ["idle"] : ["finished", "aborted"]
            check(item, "\(label)：\(identifier) 本机局次 \(runState(instance(identifier)))", expected.contains(runState(instance(identifier))), "")
        }
        // 回大厅
        let returned = host.room("return_to_lobby")
        let lobby = (returned["ok"] as? Bool) == true && benchWait(timeout: 4) {
            self.order.allSatisfy { identifier in
                let status = self.instance(identifier).status()
                return benchText(status, "room.snapshot.state.kind") == "lobby" && !benchFlag(status, "room.controlsLocked")
                    && !benchFlag(status, "room.ready.consent")
            }
        }
        check("2P-1.10", "\(label)：房主返回大厅，\(order.count) 台都回到大厅，运行态解锁，全部回到未 Ready", lobby, "\(returned["code"] ?? "ok")")
        let start = benchPath(host.status(), "room.start") as? [String: Any] ?? [:]
        let premature = host.room("start_match")
        check("2P-1.10", "\(label)：回大厅后可以直接开下一轮，但没人 Ready 就开不了（canStart = false，\(premature["code"] ?? "?")）",
              lobby && (start["canStart"] as? Bool) == false && premature["code"] as? String == "hostNotReady", "\(start) / \(premature["code"] ?? "ok")")
    }

    @discardableResult
    func playMatch(_ label: String, item: String, participants: [String], auto: Int, transition: Int, teleop: Int,
                   hooks: Hooks = Hooks(), expectEndReason: String = "completed", completesNaturally: Bool = true, backToIdle: [String] = []) -> Round? {
        guard armMatch(label, item: item, participants: participants, auto: auto, transition: transition, teleop: teleop, hooks: hooks) != nil else {
            return nil
        }
        finishMatch(label, participants: participants, auto: auto, transition: transition, teleop: teleop,
                    expectEndReason: expectEndReason, completesNaturally: completesNaturally, backToIdle: backToIdle)
        return rounds.last(where: { $0.label == label })
    }

    /// 记一个要量「事件 → 首个失能控制包」的时刻。事件时刻取实例处理完这条命令那一刻（tDone）：处理完之后不该再有使能包，
    /// 所以这段窗口的使能包从它数起（after = handled）。实例处理时同步发出的那个失能包比 tDone 早一点，不算「之后的」。
    func noteLatency(_ name: String, _ handle: InstanceHandle, _ reply: [String: Any]?, limitMilliseconds: Double? = 200) {
        guard let reply, let done = (reply["tDone"] as? NSNumber)?.uint64Value else { return }
        latencyMoments.append(LatencyMoment(name: name, instance: handle.identifier, at: done,
                                            issued: (reply["tIssued"] as? NSNumber)?.uint64Value ?? done, limitMilliseconds: limitMilliseconds,
                                            after: .handled))
    }

    // MARK: 2P-1.9 ~ 2P-1.11 基础对局

    func scenarioMatches() throws {
        // 干净局：全员按时间表跑完，用来量同步偏差。
        // beforeTeleop / duringTeleop 只给负对照用（往没参赛的 C、或参赛的 B 的记录里做手脚）；正常联测里它们什么也不做。
        for index in 1...options.cleanRounds {
            playMatch("clean-\(index)", item: "2P-1.9", participants: ["H", "A", "B"], auto: 4, transition: 2, teleop: 4,
                      hooks: Hooks(beforeTeleop: {
                          self.negativeControl("clean-\(index)", "B", at: .beforeTeleop)
                      }, duringTeleop: {
                          self.negativeControl("clean-\(index)", "C", at: .duringTeleop)
                          self.negativeControl("clean-\(index)", "B", at: .duringTeleop)
                      }))
        }
        verifyNoVisibleWindows("2P-1.3", "对局进行中")

        // 房主中止本局 → 返回大厅 → 下一轮仍须逐台人工 Ready
        playMatch("abort", item: "2P-1.10", participants: ["H", "A", "B"], auto: 4, transition: 2, teleop: 4,
                  hooks: Hooks(duringAuto: { _ in
                      let (abortTiming, reply) = self.host.roomWithTiming("abort_match")
                      let stopped = ["H", "A", "B"].allSatisfy { identifier in
                          self.instance(identifier).wait(timeout: 1) { _ in !self.isEnabled(self.instance(identifier)) }
                      }
                      let reason = benchText(self.host.status(), "room.snapshot.state.endReason") ?? "nil"
                      self.check("2P-1.10", "房主「中止本局」：权威状态立即 finished、结束原因 \(reason)，三台当帧失能",
                                 (reply["ok"] as? Bool) == true && stopped && reason == "abortedByHost", "\(reply["code"] ?? "ok") endReason=\(reason)")
                      for identifier in ["A", "B"] {
                          self.check("2P-1.10", "\(identifier) 看到本局被房主中止（本机局次 \(self.runState(self.instance(identifier)))）",
                                     self.runState(self.instance(identifier)) == "finished", self.runState(self.instance(identifier)))
                      }
                      let again = self.host.room("abort_match")
                      self.check("2P-1.10", "同一局不能中止两次：\(again["code"] ?? "ok")", again["code"] as? String == "noActiveMatch", "\(again["code"] ?? "ok")")
                      // 三台都量「事件 → 首个失能包」：事件时刻取房主处理完中止命令的那一刻（成员要等房主的权威状态推过来才失能）。
                      // 原先只量 A，而且从「三台都已失能之后」起算，量到的是下一拍的间隔，不是反应时延（#327）
                      for identifier in ["H", "A", "B"] {
                          self.noteLatency("房主中止本局", self.instance(identifier), abortTiming)
                      }
                      // 负对照：往房主的记录里追加一个带使能位的包（正常联测里什么也不做）
                      self.negativeControl("abort", "H", at: .abort)
                  }), expectEndReason: "abortedByHost", completesNaturally: false)

        // 本机回车（前台 / 全局）：只停本车
        playMatch("local-stop", item: "2P-1.11", participants: ["H", "A", "B"], auto: 6, transition: 2, teleop: 4,
                  hooks: Hooks(duringAuto: { _ in
                      let hostEnabledBefore = self.isEnabled(self.host)
                      let foreground = self.memberA.call(["cmd": "stopKey", "key": "enter", "source": "foreground", "textFocused": false])
                      let global = self.memberB.call(["cmd": "stopKey", "key": "enter", "source": "global"])
                      self.noteLatency("前台回车（主回车 / 小键盘回车在壳层都归一为 enter）", self.memberA, foreground)
                      self.noteLatency("全局回车", self.memberB, global)
                      self.check("2P-1.11", "比赛中 A 按前台回车、B 按全局回车：两个入口都被处理，H 之前确实在使能",
                                 (foreground?["result"] as? Bool) == true && (global?["result"] as? Bool) == true && hostEnabledBefore, "")
                      let stopped = ["A", "B"].allSatisfy { identifier in
                          self.instance(identifier).wait(timeout: 1) { _ in !self.isEnabled(self.instance(identifier)) }
                      }
                      let reasons = ["A", "B"].map { "\($0)=\(self.runReason(self.instance($0)))" }
                      self.check("2P-1.11", "回车立即停本车并记 localDisable：\(reasons.joined(separator: "，"))",
                                 stopped && reasons == ["A=localDisable", "B=localDisable"], reasons.joined(separator: "，"))
                      self.check("2P-1.11", "房主的车不因成员的本机回车被停：H 仍在使能、局次仍在进行",
                                 self.isEnabled(self.host) && self.runState(self.host) == "running", "")
                      self.check("2P-1.11", "按回车的实例仍留在房间里（链路连通、房间没散）",
                                 ["A", "B"].allSatisfy { benchText(self.instance($0).status(), "room.link") == "connected" }, "")
                      // 负对照：让被停下的 A 从此不再写控制包记录，看事后「停机之后零使能包」的断言会不会被空记录蒙过去
                      self.negativeControl("local-stop", "A", at: .localStop)
                  }, beforeStartCommand: {
                      // 负对照：房主中止本局之后、这一局开赛命令之前，往房主的记录里塞一个使能包（正常联测里什么也不做）。
                      // 中止之后的零使能窗口原先提前 50 ms 收尾，这个包查不到（#373）
                      self.negativeControl("local-stop", "H", at: .beforeStartCommand)
                  }))

        // Space 急停：停本车并锁存；其他车不受影响；复位后不自动使能
        playMatch("local-estop", item: "2P-1.11", participants: ["H", "A", "B"], auto: 6, transition: 2, teleop: 4,
                  hooks: Hooks(duringAuto: { _ in
                      let foreground = self.memberA.call(["cmd": "stopKey", "key": "space", "source": "foreground", "textFocused": false])
                      let global = self.memberB.call(["cmd": "stopKey", "key": "space", "source": "global"])
                      self.noteLatency("前台 Space", self.memberA, foreground)
                      self.noteLatency("全局 Space", self.memberB, global)
                      self.check("2P-1.11", "比赛中 A 按前台 Space、B 按全局 Space：两个入口都被处理",
                                 (foreground?["result"] as? Bool) == true && (global?["result"] as? Bool) == true, "")
                      let latched = ["A", "B"].allSatisfy { identifier in
                          self.instance(identifier).wait(timeout: 1) {
                              !self.isEnabled(self.instance(identifier)) && benchFlag($0, "estopLatched")
                                  && benchText($0, "room.run.reason") == "localEstop"
                          }
                      }
                      self.check("2P-1.11", "Space 停本车并锁存：A、B 失能、estopLatched、run.reason = localEstop", latched,
                                 ["A", "B"].map { "\($0)=\(self.isEnabled(self.instance($0)))/\(benchFlag(self.instance($0).status(), "estopLatched"))/\(self.runReason(self.instance($0)))" }.joined(separator: " "))
                      self.check("2P-1.11", "其他车不因本机 Space 被远程停机：H 仍在使能", self.isEnabled(self.host), "")
                      // 人工复位：清锁存（模拟器随重启代码请求一起清）；复位后保持失能、未 Ready
                      for identifier in ["A", "B"] { _ = self.instance(identifier).call(["cmd": "clearEstop"]) }
                      let cleared = ["A", "B"].allSatisfy { identifier in
                          self.instance(identifier).wait(timeout: 4) { !benchFlag($0, "estopLatched") && (benchPath($0, "robot.estop") as? Bool) == false }
                      }
                      Thread.sleep(forTimeInterval: 0.6)
                      let stays = ["A", "B"].allSatisfy { identifier in
                          let status = self.instance(identifier).status()
                          return !self.isEnabled(self.instance(identifier)) && !benchFlag(status, "room.ready.consent")
                              && (benchPath(status, "room.local") as? [String: Any] ?? [:])["isReady"] as? Bool == false
                      }
                      self.check("2P-1.11", "人工复位后：A、B 的锁存清除、模拟器也清了急停，但保持失能、未 Ready，没有自动使能", cleared && stays, "")
                      let again = self.memberB.room("set_ready", ["ready": true])
                      self.check("2P-1.11", "复位后比赛还在进行，重新 Ready 被拒（房间已不在大厅）：\(again["code"] ?? "ok")",
                                 (again["ok"] as? Bool) == false, "居然被接受了")
                  }))

        // 自动段 A-Stop（Backspace）与 Teleop 段 Backspace 的对照
        playMatch("astop", item: "2P-1.11", participants: ["H", "A", "B"], auto: 6, transition: 2, teleop: 5,
                  hooks: Hooks(duringAuto: { _ in
                      let reply = self.memberA.call(["cmd": "stopKey", "key": "backspace", "source": "foreground"])
                      self.noteLatency("Auto 段 Backspace（A-Stop）", self.memberA, reply)
                      let stopped = self.memberA.wait(timeout: 1) { !self.isEnabled(self.memberA) && benchText($0, "room.run.reason") == "autonomousStop" }
                      self.check("2P-1.11", "自动段按 Backspace（A-Stop）：A 当帧失能并记 autonomousStop，H 不受影响",
                                 (reply?["result"] as? Bool) == true && stopped && self.isEnabled(self.host), "\(reply?["result"] ?? "nil")")
                  }, duringTeleop: {
                      let reply = self.memberB.call(["cmd": "stopKey", "key": "backspace", "source": "foreground"])
                      self.check("2P-1.11", "Teleop 段按 Backspace 不是 A-Stop：入口不处理，B 仍在使能",
                                 (reply?["result"] as? Bool) == false && self.isEnabled(self.memberB), "\(reply?["result"] ?? "nil")")
                  }))

        // 空闲时的全局回车与输入框里的前台回车都不算停机指令
        let idleGlobal = memberA.call(["cmd": "stopKey", "key": "enter", "source": "global"])
        let idleFocused = memberA.call(["cmd": "stopKey", "key": "enter", "source": "foreground", "textFocused": true])
        check("2P-1.11", "大厅空闲时：全局回车与输入框里的前台回车都不处理（别的应用、输入框里的按键不被吞）",
              (idleGlobal?["result"] as? Bool) == false && (idleFocused?["result"] as? Bool) == false, "")
    }
}
