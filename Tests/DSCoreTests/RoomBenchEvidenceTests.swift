import Foundation
import DSCoreRoomBenchEvidence

// MARK: 联机练习房间 5A 联测驱动的证据分析（Tests/DSCoreRoomBenchEvidence）
// 切点、同步偏差、迟到量与关键时刻都拿已知时间戳核对；时间戳取自 2026-12-16 那轮 5A 的真实量级（系统单调时钟，纳秒）。

private let roomBenchMillisecond: UInt64 = 1_000_000
private let roomBenchSecond: UInt64 = 1_000_000_000
private let roomBenchStart: UInt64 = 2_771_835_164_499

/// 一段状态不变的控制包：从 `first` 起每 20 ms 一个，共 `count` 个。
private func roomBenchRun(first: UInt64, count: Int, enabled: Bool, mode: Int) -> [ControlPacket] {
    (0..<count).map { ControlPacket(at: first + UInt64($0) * 20_000_000, enabled: enabled, mode: mode) }
}

/// 往临时目录写文件并返回路径；用完由调用方删掉整个目录。
private func roomBenchScratchDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("roombench-evidence-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func roomBenchControlLine(_ at: UInt64, enabled: Bool, mode: Int) -> String {
    "{\"bytes\":1024,\"dir\":\"controlOut\",\"enabled\":\(enabled),\"estop\":false,\"hex\":\"\",\"mode\":\(mode),\"seq\":1,\"t\":\(at)}"
}

func roomBenchEvidenceEdgesTests() {
    // 一局 4 / 2 / 4 秒：武装期失能 → Auto 使能 → 过渡段失能 → Teleop 使能 → 结束失能，全程每 20 ms 一个包
    let autoEnable = roomBenchStart + 5_000_000_000
    let transition = autoEnable + 4 * roomBenchSecond
    let teleop = transition + 2 * roomBenchSecond
    let end = teleop + 4 * roomBenchSecond
    var packets = roomBenchRun(first: roomBenchStart, count: 250, enabled: false, mode: 0)
    packets += roomBenchRun(first: autoEnable, count: 200, enabled: true, mode: 2)
    packets += roomBenchRun(first: transition, count: 100, enabled: false, mode: 0)
    packets += roomBenchRun(first: teleop, count: 200, enabled: true, mode: 0)
    packets += roomBenchRun(first: end, count: 50, enabled: false, mode: 0)
    let edges = ControlEdges.compute(packets)
    let expected: [ScheduleEdge: UInt64] = [.start: autoEnable, .transition: transition, .teleop: teleop, .end: end]
    for edge in ScheduleEdge.allCases {
        check(edges.timestamp(for: edge) == expected[edge], "四个切点各取首个对应控制包：\(edge.rawValue) 应为 \(expected[edge]!)，得到 \(edges.timestamp(for: edge).map(String.init) ?? "无")")
    }
    check(edges.autoEnable == autoEnable && edges.transitionDisable == transition && edges.teleopEnable == teleop && edges.endDisable == end,
          "切点字段的取值与按切点取出的时刻一致")
    check(ScheduleEdge.allCases.map(\.edgeKey) == ["autoEnable", "transitionDisable", "teleopEnable", "endDisable"],
          "切点在 sync-deviation.json 里的键名不变")
    check(edges.packets == 800, "窗口内的包数：250 + 200 + 100 + 200 + 50 = 800 个，得到 \(edges.packets)")
    check(edges.enabledPackets == 400, "使能包数：Auto 200 + Teleop 200，得到 \(edges.enabledPackets)")

    // 没起跑的实例：四个切点都没有
    let idle = ControlEdges.compute(roomBenchRun(first: roomBenchStart, count: 400, enabled: false, mode: 0))
    check(idle.autoEnable == nil && idle.transitionDisable == nil && idle.teleopEnable == nil && idle.endDisable == nil,
          "整局失能的记录里没有任何切点")
    check(idle.enabledPackets == 0 && idle.packets == 400, "整局失能的记录：使能包 0 个，控制包 400 个（得到 \(idle.enabledPackets) / \(idle.packets)）")

    // 大厅里以 Teleop 模式手动使能过不算 Auto 起跑；起跑只认模式 2 的使能包
    var lobby = roomBenchRun(first: roomBenchStart, count: 5, enabled: true, mode: 0)
    lobby += roomBenchRun(first: roomBenchStart + 100_000_000, count: 5, enabled: false, mode: 0)
    lobby += roomBenchRun(first: roomBenchStart + 200_000_000, count: 5, enabled: true, mode: 2)
    let afterLobby = ControlEdges.compute(lobby)
    check(afterLobby.autoEnable == roomBenchStart + 200_000_000 && afterLobby.enabledPackets == 10,
          "Teleop 模式的使能包不算 Auto 起跑（首个 Auto 使能包在 \(afterLobby.autoEnable.map(String.init) ?? "无")）")

    // 起跑后一直使能、还没失能：只有起跑一个切点
    let neverDisabled = ControlEdges.compute(roomBenchRun(first: roomBenchStart, count: 300, enabled: true, mode: 2))
    check(neverDisabled.autoEnable == roomBenchStart && neverDisabled.transitionDisable == nil
              && neverDisabled.teleopEnable == nil && neverDisabled.endDisable == nil && neverDisabled.enabledPackets == 300,
          "只有 Auto 使能、没有失能包时只认出起跑一个切点")

    // 过渡段之后以 Auto 模式再冒出来的使能包不是 Teleop 再使能，但照样算使能包
    var wrongMode = roomBenchRun(first: roomBenchStart, count: 10, enabled: true, mode: 2)
    wrongMode += roomBenchRun(first: roomBenchStart + 1 * roomBenchSecond, count: 10, enabled: false, mode: 0)
    wrongMode += roomBenchRun(first: roomBenchStart + 2 * roomBenchSecond, count: 10, enabled: true, mode: 2)
    let anomaly = ControlEdges.compute(wrongMode)
    check(anomaly.teleopEnable == nil && anomaly.endDisable == nil && anomaly.enabledPackets == 20,
          "过渡段失能之后以 Auto 模式重新使能：不是 Teleop 切点，但 20 个使能包一个不少地数到")
}

func roomBenchEvidenceControlRecordTests() {
    let directory = roomBenchScratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("A/control.jsonl")
    let second = directory.appendingPathComponent("A-2/control.jsonl")
    try? FileManager.default.createDirectory(at: directory.appendingPathComponent("A"), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: directory.appendingPathComponent("A-2"), withIntermediateDirectories: true)
    var text = ""
    for index in 0..<6 { text += roomBenchControlLine(roomBenchStart + UInt64(index) * 20_000_000, enabled: index == 3, mode: index == 3 ? 2 : 0) + "\n" }
    // 应答包与 TCP 帧混在里面，不是控制包
    text += "{\"bytes\":85,\"dir\":\"responseIn\",\"enabled\":true,\"estop\":false,\"mode\":0,\"seq\":1,\"t\":\(roomBenchStart + 30_000_000)}\n"
    text += "{\"bytes\":2,\"dir\":\"tcpOut\",\"t\":\(roomBenchStart + 40_000_000)}\n"
    try? text.write(toFile: first.path, atomically: true, encoding: .utf8)
    // 第二次进程的记录接在后面
    let restart = roomBenchStart + 60_000_000_000
    try? (roomBenchControlLine(restart, enabled: false, mode: 0) + "\n" + roomBenchControlLine(restart + 20_000_000, enabled: true, mode: 0) + "\n")
        .write(toFile: second.path, atomically: true, encoding: .utf8)

    // 窗口两端都算在内；只取控制包；历次进程按先后接起来
    let read = ControlRecord.read(files: [first.path, second.path, directory.appendingPathComponent("没有这个文件/control.jsonl").path],
                                  from: roomBenchStart + 20_000_000, to: restart + 20_000_000)
    check(read.packets.count == 7, "窗口内 7 个控制包（第一份 5 个、第二份 2 个），得到 \(read.packets.count)")
    check(read.packets.first == ControlPacket(at: roomBenchStart + 20_000_000, enabled: false, mode: 0)
              && read.packets.last == ControlPacket(at: restart + 20_000_000, enabled: true, mode: 0),
          "窗口两端都算在内，记录按时间先后排列")
    check(read.packets[2] == ControlPacket(at: roomBenchStart + 60_000_000, enabled: true, mode: 2),
          "使能位与模式从记录里原样读出，应答包与 TCP 帧不算控制包")

    let inside = ControlRecord.read(files: [first.path], from: roomBenchStart + 20_000_000, to: roomBenchStart + 60_000_000)
    check(inside.packets.map(\.at) == [roomBenchStart + 20_000_000, roomBenchStart + 40_000_000, roomBenchStart + 60_000_000],
          "窗口 [from, to] 闭区间：恰好落在两端上的包都取，窗外的不取")

    // 文件不存在、文件为空：都是空读数
    let missing = ControlRecord.read(files: [directory.appendingPathComponent("没有/control.jsonl").path], from: 0, to: UInt64.max)
    check(missing.packets.isEmpty, "读不到文件时得到空读数")
    try? "".write(toFile: directory.appendingPathComponent("empty.jsonl").path, atomically: true, encoding: .utf8)
    let empty = ControlRecord.read(files: [directory.appendingPathComponent("empty.jsonl").path], from: 0, to: UInt64.max)
    check(empty.packets.isEmpty, "空文件得到空读数")

    // 判读不了的行（没有使能位或模式）不进控制包列表
    let torn = directory.appendingPathComponent("torn.jsonl")
    try? (roomBenchControlLine(roomBenchStart, enabled: false, mode: 0) + "\n"
          + "{\"bytes\":1024,\"decoded\":false,\"dir\":\"controlOut\",\"hex\":\"\",\"t\":\(roomBenchStart + 20_000_000)}\n"
          + "{\"dir\":\"controlOut\",\"mode\":2,\"t\":\(roomBenchStart + 40_000_000)}\n"
          + "{\"dir\":\"controlOut\",\"enabled\":true,\"t\":\(roomBenchStart + 50_000_000)}\n"
          + roomBenchControlLine(roomBenchStart + 60_000_000, enabled: true, mode: 0) + "\n")
        .write(toFile: torn.path, atomically: true, encoding: .utf8)
    let partial = ControlRecord.read(files: [torn.path], from: 0, to: UInt64.max)
    check(partial.packets == [ControlPacket(at: roomBenchStart, enabled: false, mode: 0),
                              ControlPacket(at: roomBenchStart + 60_000_000, enabled: true, mode: 0)],
          "能判读的控制包照常读出；判读不了的行不进控制包列表")
}

func roomBenchEvidenceSyncStatisticsTests() {
    // 时间表的标称偏移：从统一开赛时刻算起，四个切点各一段
    let edges = ScheduleEdge.allCases
    check(edges.map { $0.nominalOffset(auto: 4, transition: 2, teleop: 4) } == [0, 4_000_000_000, 6_000_000_000, 10_000_000_000],
          "4 / 2 / 4 的时间表：四个切点的标称偏移是 0 / 4 / 6 / 10 秒（换成纳秒）")
    check(edges.map { $0.nominalOffset(auto: 999, transition: 999, teleop: 999) } == [0, 999_000_000_000, 1_998_000_000_000, 2_997_000_000_000],
          "时长的上限 999 秒：标称偏移 0 / 999 / 1998 / 2997 秒（换成纳秒）")

    // 极差：最大值减最小值，毫秒；与给出顺序无关；相减不回绕
    let a = roomBenchStart
    check(abs(SyncStatistics.spreadMilliseconds([a, a + 41 * roomBenchMillisecond, a + 5 * roomBenchMillisecond]) - 41) < 1e-9,
          "三个时刻的极差是 41 ms")
    check(abs(SyncStatistics.spreadMilliseconds([a + 5 * roomBenchMillisecond, a, a + 41 * roomBenchMillisecond]) - 41) < 1e-9,
          "极差与时刻的给出顺序无关")
    check(SyncStatistics.spreadMilliseconds([a + 39_421_625, a]) == 39.421625 && SyncStatistics.spreadMilliseconds([a, a + 39_421_625]) == 39.421625,
          "谁先谁后不固定，相减不回绕")
    check(SyncStatistics.spreadMilliseconds([a, a, a]) == 0 && SyncStatistics.spreadMilliseconds([]) == 0, "同一时刻的极差是 0")
    check(SyncStatistics.differenceMilliseconds(a + 18_125_125, a + 250) == 18.124875, "两两差值取绝对值，毫秒")

    // 三个实例在一局里的四个切点：2026-12-16 那轮 5A 的 clean-1，统一开赛时刻与首包时间戳取自 sync-deviation.json
    let start: UInt64 = 2_771_835_164_499
    let cuts: [String: [UInt64]] = ["H": [2_771_839_967_958, 2_775_873_063_625, 2_777_860_181_500, 2_781_846_452_958],
                                    "A": [2_771_860_146_875, 2_775_880_852_166, 2_777_879_849_750, 2_781_846_492_916],
                                    "B": [2_771_881_259_083, 2_775_841_430_541, 2_777_881_248_166, 2_781_846_385_916]]
    let late: [String: [Double]] = ["H": [4.803459, 37.899126, 25.017001, 11.288459],
                                    "A": [24.982376, 45.687667, 44.685251, 11.328417],
                                    "B": [46.094584, 6.266042, 46.083667, 11.221417]]
    let spread: [Double] = [41.291125, 39.421625, 21.066666, 0.107]
    func near(_ actual: Double, _ expected: Double) -> Bool { abs(actual - expected) < 1e-6 }

    // 迟到量（#310）：首个对应控制包比「开赛时刻 + 标称偏移」晚多少毫秒。三个实例、四个切点逐个验。
    for (index, edge) in ScheduleEdge.allCases.enumerated() {
        for identifier in ["H", "A", "B"] {
            let actual = SyncStatistics.latenessMilliseconds(packetAt: cuts[identifier]![index], startAt: start,
                                                             edge: edge, auto: 4, transition: 2, teleop: 4)
            check(near(actual, late[identifier]![index]),
                  "\(identifier) 的 \(edge.rawValue) 切点相对权威时间表迟到 \(late[identifier]![index]) ms（得到 \(actual)）")
        }
    }
    check(near(SyncStatistics.latenessMilliseconds(packetAt: start + 4_023_412_749, startAt: start, edge: .transition, auto: 4, transition: 2, teleop: 4), 23.412749),
          "过渡首包距开赛 4023.412749 ms 时，相对时间表的迟到量是 23.412749 ms（Issue #310 的例子）")
    check(near(SyncStatistics.latenessMilliseconds(packetAt: start + 3_990_000_000, startAt: start, edge: .transition, auto: 4, transition: 2, teleop: 4), -10),
          "比标称时刻早到的包，迟到量是负数")
    check(near(SyncStatistics.latenessMilliseconds(packetAt: start, startAt: start, edge: .start, auto: 4, transition: 2, teleop: 4), 0), "开赛那一刻发出的 Auto 使能包迟到 0 ms")

    // 同步偏差：只在各实例之间相减，与时间表无关。两两差值按切点列出（H–A、A–B、B–H）
    let pairs: [[Double]] = [[20.178917, 7.788541, 19.668250, 0.039958], [21.112208, 39.421625, 1.398416, 0.107],
                             [41.291125, 31.633084, 21.066666, 0.067042]]
    for (index, edge) in ScheduleEdge.allCases.enumerated() {
        let values = ["H", "A", "B"].map { cuts[$0]![index] }
        check(near(SyncStatistics.spreadMilliseconds(values), spread[index]),
              "\(edge.rawValue) 切点三台的极差是 \(spread[index]) ms（得到 \(SyncStatistics.spreadMilliseconds(values))）")
        check(near(SyncStatistics.differenceMilliseconds(values[0], values[1]), pairs[0][index])
              && near(SyncStatistics.differenceMilliseconds(values[1], values[2]), pairs[1][index])
              && near(SyncStatistics.differenceMilliseconds(values[2], values[0]), pairs[2][index]),
              "\(edge.rawValue) 切点的两两差值是 \(pairs.map { $0[index] }) ms")
        // 极差等于两两差值里最大的那一个
        check(near(SyncStatistics.spreadMilliseconds(values), pairs.map { $0[index] }.max()!),
              "\(edge.rawValue) 切点的极差就是三组两两差值的最大值")
    }

    // 两个量分开算：三台在过渡切点一起晚 2 秒，同步偏差不变，迟到量各多 2000 ms
    let shifted = ["H", "A", "B"].map { cuts[$0]![1] + 2 * roomBenchSecond }
    check(near(SyncStatistics.spreadMilliseconds(shifted), 39.421625), "三台一起晚 2 秒：极差仍是 39.421625 ms")
    for identifier in ["H", "A", "B"] {
        let actual = SyncStatistics.latenessMilliseconds(packetAt: cuts[identifier]![1] + 2 * roomBenchSecond, startAt: start, edge: .transition, auto: 4, transition: 2, teleop: 4)
        check(near(actual, late[identifier]![1] + 2000), "三台一起晚 2 秒：\(identifier) 的过渡迟到量多出 2000 ms（得到 \(actual)）")
    }
    // 换一份时间表、同一批包：迟到量跟着标称偏移变，同步偏差一个数都不动
    for (index, edge) in ScheduleEdge.allCases.enumerated() {
        let values = ["H", "A", "B"].map { cuts[$0]![index] }
        check(near(SyncStatistics.spreadMilliseconds(values), spread[index]), "时间表改成 9 / 3 / 7 不影响 \(edge.rawValue) 切点的极差")
    }
    check(near(SyncStatistics.latenessMilliseconds(packetAt: cuts["H"]![1], startAt: start, edge: .transition, auto: 9, transition: 3, teleop: 7), -4962.100874),
          "时间表改成 9 / 3 / 7：房主的过渡首包比标称时刻早 4962.100874 ms")
}

func roomBenchEvidenceAfterMomentTests() {
    // 事件那一刻还在使能：之后两个使能包、一个失能包，再冒出三个使能包
    var packets = roomBenchRun(first: roomBenchStart, count: 2, enabled: true, mode: 2)
    packets += [ControlPacket(at: roomBenchStart + 40_000_000, enabled: false, mode: 0)]
    packets += roomBenchRun(first: roomBenchStart + 60_000_000, count: 2, enabled: true, mode: 0)
    packets += [ControlPacket(at: roomBenchStart + 100_000_000, enabled: false, mode: 0),
                ControlPacket(at: roomBenchStart + 120_000_000, enabled: true, mode: 0),
                ControlPacket(at: roomBenchStart + 140_000_000, enabled: false, mode: 0)]
    let handled = roomBenchStart + 10_000_000
    let after = AfterMoment.compute(handled, in: packets)
    check(after.firstDisabled == roomBenchStart + 40_000_000, "关键时刻之后的首个失能包是 40 ms 那一个")
    check(after.enabledAfterFirstDisable == 3, "首个失能包之后又出现了 3 个使能包（得到 \(after.enabledAfterFirstDisable)）")
    let later = AfterMoment.compute(roomBenchStart + 100_000_000, in: packets)
    check(later.firstDisabled == roomBenchStart + 100_000_000 && later.enabledAfterFirstDisable == 1,
          "关键时刻落在失能包上：它自己是首个失能包，之后的使能包照数")
    let idle = AfterMoment.compute(roomBenchStart + 1 * roomBenchSecond, in: packets)
    check(idle == AfterMoment(), "关键时刻之后没有任何包：没有失能包，也没有使能包")
}

/// 联测驱动证据分析的全部回归。
func runRoomBenchEvidenceTests() {
    runTest("roomBenchEvidenceEdges", roomBenchEvidenceEdgesTests)
    runTest("roomBenchEvidenceControlRecord", roomBenchEvidenceControlRecordTests)
    runTest("roomBenchEvidenceSyncStatistics", roomBenchEvidenceSyncStatisticsTests)
    runTest("roomBenchEvidenceAfterMoment", roomBenchEvidenceAfterMomentTests)
}
