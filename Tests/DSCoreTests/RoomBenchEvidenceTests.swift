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
    check(read.files == 2 && read.lastPacketAt == restart + 20_000_000, "读到的文件数是 2（读不到的那个不算），整份记录的最后一个控制包是 \(read.lastPacketAt.map(String.init) ?? "无")")
    check(read.unparseableLines == 0 && read.missingTimestamp == 0 && read.unreadable.isEmpty && read.outOfOrder == 0,
          "完好的记录：坏行、缺时间戳、判读不了、时间逆序的计数都是 0")
    let narrowed = read.narrowed(from: roomBenchStart + 40_000_000, to: restart)
    check(narrowed.packets.map(\.at) == [roomBenchStart + 40_000_000, roomBenchStart + 60_000_000, roomBenchStart + 80_000_000,
                                          roomBenchStart + 100_000_000, restart],
          "把读数收窄到更小的窗口：只留窗口里的控制包（得到 \(narrowed.packets.count) 个）")

    let inside = ControlRecord.read(files: [first.path], from: roomBenchStart + 20_000_000, to: roomBenchStart + 60_000_000)
    check(inside.packets.map(\.at) == [roomBenchStart + 20_000_000, roomBenchStart + 40_000_000, roomBenchStart + 60_000_000],
          "窗口 [from, to] 闭区间：恰好落在两端上的包都取，窗外的不取")

    // 文件不存在、文件为空：都是空读数
    let missing = ControlRecord.read(files: [directory.appendingPathComponent("没有/control.jsonl").path], from: 0, to: UInt64.max)
    check(missing.packets.isEmpty && missing.files == 0 && missing.lastPacketAt == nil, "读不到文件时得到空读数")
    try? "".write(toFile: directory.appendingPathComponent("empty.jsonl").path, atomically: true, encoding: .utf8)
    let empty = ControlRecord.read(files: [directory.appendingPathComponent("empty.jsonl").path], from: 0, to: UInt64.max)
    check(empty.packets.isEmpty && empty.files == 1 && empty.lastPacketAt == nil, "空文件得到空读数")

    // 判读不了的行（没有使能位或模式）不进控制包列表，但留下时刻
    let torn = directory.appendingPathComponent("torn.jsonl")
    try? (roomBenchControlLine(roomBenchStart, enabled: false, mode: 0) + "\n"
          + "{\"bytes\":1024,\"decoded\":false,\"dir\":\"controlOut\",\"hex\":\"\",\"t\":\(roomBenchStart + 20_000_000)}\n"
          + "{\"dir\":\"controlOut\",\"mode\":2,\"t\":\(roomBenchStart + 40_000_000)}\n"
          + "{\"dir\":\"controlOut\",\"enabled\":true,\"t\":\(roomBenchStart + 50_000_000)}\n"
          + "{\"dir\":\"controlOut\",\"enabled\":\"true\",\"mode\":0,\"t\":\(roomBenchStart + 55_000_000)}\n"
          + "{\"dir\":\"controlOut\",\"enabled\":1,\"mode\":0,\"t\":\(roomBenchStart + 58_000_000)}\n"
          + "{\"dir\":\"controlOut\",\"enabled\":false,\"mode\":2.5,\"t\":\(roomBenchStart + 59_000_000)}\n"
          + roomBenchControlLine(roomBenchStart + 60_000_000, enabled: true, mode: 0) + "\n")
        .write(toFile: torn.path, atomically: true, encoding: .utf8)
    let partial = ControlRecord.read(files: [torn.path], from: 0, to: UInt64.max)
    check(partial.packets == [ControlPacket(at: roomBenchStart, enabled: false, mode: 0),
                              ControlPacket(at: roomBenchStart + 60_000_000, enabled: true, mode: 0)],
          "能判读的控制包照常读出；判读不了的行不进控制包列表")
    check(partial.unreadable == [roomBenchStart + 20_000_000, roomBenchStart + 40_000_000, roomBenchStart + 50_000_000,
                                 roomBenchStart + 55_000_000, roomBenchStart + 58_000_000, roomBenchStart + 59_000_000],
          "判读不了的控制包留下时刻：解码失败、缺使能位、缺模式、使能位是字符串、使能位是数字、模式带小数点，共 6 个（得到 \(partial.unreadable.count) 个）")
    check(partial.lastPacketAt == roomBenchStart + 60_000_000 && partial.unparseableLines == 0 && partial.missingTimestamp == 0,
          "判读不了的行不算坏行也不算缺时间戳")

    // 坏行与缺时间戳的行分开记，而且不分窗口：它们没法确定时刻，整份记录都得打折看
    let broken = directory.appendingPathComponent("broken.jsonl")
    try? (roomBenchControlLine(roomBenchStart, enabled: false, mode: 0) + "\n"
          + "{\"alliance\":0,\"bytes\":1024,\"dir\":\"controlOut\",\"enab\n"
          + "{\"bytes\":85,\"dir\":\"responseIn\",\"t\":not json\n"
          + "{\"bytes\":1024,\"dir\":\"controlOut\",\"enabled\":false,\"mode\":0,\"seq\":4}\n"
          + "{\"dir\":\"controlOut\",\"enabled\":false,\"mode\":0,\"t\":\"abc\"}\n"
          + "{\"dir\":\"controlOut\",\"enabled\":false,\"mode\":0,\"t\":true}\n"
          + roomBenchControlLine(roomBenchStart + 2 * roomBenchSecond, enabled: true, mode: 0) + "\n")
        .write(toFile: broken.path, atomically: true, encoding: .utf8)
    let damaged = ControlRecord.read(files: [broken.path], from: roomBenchStart + roomBenchSecond, to: UInt64.max)
    check(damaged.packets.map(\.at) == [roomBenchStart + 2 * roomBenchSecond] && damaged.unreadable.isEmpty,
          "窗口里只有最后那一个控制包")
    check(damaged.unparseableLines == 2 && damaged.missingTimestamp == 3,
          "两行不是合法 JSON、三个控制包行没有可用的时刻（缺时间戳、不是数字、是布尔值），都在窗口外也照样记下（得到 \(damaged.unparseableLines) / \(damaged.missingTimestamp)）")

    // 时间逆序：记一处，控制包按记录里的先后保留，不替它排序
    let reversed = directory.appendingPathComponent("reversed.jsonl")
    try? (roomBenchControlLine(roomBenchStart, enabled: false, mode: 0) + "\n"
          + roomBenchControlLine(roomBenchStart + 40_000_000, enabled: false, mode: 0) + "\n"
          + roomBenchControlLine(roomBenchStart + 20_000_000, enabled: false, mode: 0) + "\n")
        .write(toFile: reversed.path, atomically: true, encoding: .utf8)
    let shuffled = ControlRecord.read(files: [reversed.path], from: 0, to: UInt64.max)
    check(shuffled.outOfOrder == 1 && shuffled.packets.map(\.at) == [roomBenchStart, roomBenchStart + 40_000_000, roomBenchStart + 20_000_000]
              && shuffled.lastPacketAt == roomBenchStart + 40_000_000,
          "时间逆序记一处，控制包保持记录里的先后")
    let calm = shuffled.narrowed(from: roomBenchStart, to: roomBenchStart + 20_000_000)
    check(calm.outOfOrder == 0 && calm.packets.map(\.at) == [roomBenchStart, roomBenchStart + 20_000_000],
          "把读数收窄到逆序那一对之外（窗口 [开赛, 开赛 + 20 ms] 只含第一、第三个包，且先后正常）：窗口里不再算逆序")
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

// MARK: 「不该有使能包」的判定（#311）
// 四个故障场景按已知时间戳搭出记录：Auto 起跑 → 出事那一帧失能 → 之后一直是失能包。
// 注入的使能包、空记录、坏行、缺时间戳、判读不了的行、被截断的记录都必须判不通过；证据齐全而且没有使能包才判通过。

private let roomBenchZeroTick: UInt64 = 20_000_000

/// 四个故障场景之一的记录形状。`roomBenchStart` 当作这一局的统一开赛时刻，也是驱动记的「房主发起开赛」那一刻。
private struct RoomBenchZeroScenario {
    let name: String
    let auto: Int
    let transition: Int
    let teleop: Int
    /// 出事那一帧离统一开赛时刻多少纳秒；从这一帧起实例一直失能
    let faultAt: UInt64
    /// 链路恢复的时刻（只有断链的两个场景有）。记录在那一刻没有变化，前后都是失能包
    let reconnectAt: UInt64?

    /// 记录从开赛前 5 秒开始
    static var firstLine: UInt64 { roomBenchStart - 5 * roomBenchSecond }

    static let all = [
        RoomBenchZeroScenario(name: "race-teleop", auto: 4, transition: 2, teleop: 4, faultAt: 4 * roomBenchSecond, reconnectAt: nil),
        RoomBenchZeroScenario(name: "gate-loss-auto", auto: 5, transition: 2, teleop: 4, faultAt: 1_240_000_000, reconnectAt: nil),
        RoomBenchZeroScenario(name: "link-cut", auto: 8, transition: 2, teleop: 4, faultAt: 500_000_000, reconnectAt: 7 * roomBenchSecond),
        RoomBenchZeroScenario(name: "link-blackhole", auto: 14, transition: 2, teleop: 3, faultAt: 5_240_000_000, reconnectAt: 11_500_000_000),
    ]

    /// 这一局的控制包记录：开赛前 5 秒到结束后 2 秒，每 20 ms 一个包。开赛到出事之间是 Auto 使能包，其余都是失能包。
    func lines() -> [String] {
        var result: [String] = []
        var at = RoomBenchZeroScenario.firstLine
        while at <= windowEnd {
            let elapsed = Int64(bitPattern: at) - Int64(bitPattern: roomBenchStart)
            let enabled = elapsed >= 0 && UInt64(elapsed) < faultAt
            result.append(roomBenchControlLine(at, enabled: enabled, mode: enabled ? 2 : 0))
            at += roomBenchZeroTick
        }
        return result
    }

    /// 锚点：这一局的第一个失能包，也就是出事那一帧
    var anchor: UInt64 { roomBenchStart + faultAt }
    /// 记录与断言窗口的终点：这一局结束后 2 秒
    var windowEnd: UInt64 { roomBenchStart + UInt64(auto + transition + teleop) * roomBenchSecond + 2 * roomBenchSecond }
    /// 窗口 [anchor, windowEnd] 里应有的控制包数
    var packetsInWindow: Int { Int((windowEnd - anchor) / roomBenchZeroTick) + 1 }
    func lineIndex(at: UInt64) -> Int { Int((at - RoomBenchZeroScenario.firstLine) / roomBenchZeroTick) }
    /// 记录里截至 `at`（含）的行
    func lines(through at: UInt64) -> [String] { Array(lines().prefix(lineIndex(at: at) + 1)) }
    /// 记录里去掉 (from, to] 这一段的行
    func lines(dropping from: UInt64, to: UInt64) -> [String] {
        var result = lines()
        result.removeSubrange((lineIndex(at: from) + 1)...lineIndex(at: to))
        return result
    }
    func seconds(_ at: UInt64) -> String { String(format: "%.2f", Double(at - roomBenchStart) / 1e9) }
}

/// 把这些行当成一个实例的控制包记录读出来：写进临时目录，读完删掉。
private func roomBenchZeroRead(_ lines: [String]) -> ControlRecordRead {
    let directory = roomBenchScratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try? FileManager.default.createDirectory(at: directory.appendingPathComponent("A"), withIntermediateDirectories: true)
    let path = directory.appendingPathComponent("A/control.jsonl").path
    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    return ControlRecord.read(files: [path], from: 0, to: UInt64.max)
}

/// 与驱动里「自这一局的第一个失能包起不该再使能」同样的步骤：从开赛那一刻读，拿这一局的第一个失能包当锚点，
/// 再判 [锚点, to]。记录里找不到锚点时返回 nil（驱动在这种情况下直接判不通过）。
private func roomBenchZeroAfterFirstDisable(_ lines: [String], to: UInt64) -> NoEnableCheck.Verdict? {
    let read = roomBenchZeroRead(lines).narrowed(from: roomBenchStart, to: to)
    guard let anchor = ControlEdges.compute(read.packets).transitionDisable else { return nil }
    return NoEnableCheck.verdict(read.narrowed(from: anchor, to: to), from: anchor, to: to)
}

/// 实例解码失败时写下的那一行（#311 的 undecodable 负对照做出来的也是这个形状）：合法 JSON，有时刻，但没有使能位与模式。
private func roomBenchZeroUnreadableLine(_ at: UInt64) -> String {
    "{\"bytes\":1024,\"decoded\":false,\"dir\":\"controlOut\",\"hex\":\"\",\"t\":\(at)}"
}

func roomBenchZeroEnableScenarioTests() {
    for scenario in RoomBenchZeroScenario.all {
        let end = scenario.windowEnd
        // 没做手脚：出事之后到记录末尾没有使能包，包数对得上
        let clean = roomBenchZeroAfterFirstDisable(scenario.lines(), to: end)
        check(clean?.passed == true && clean?.enabledPackets == 0 && clean?.packets == scenario.packetsInWindow,
              "\(scenario.name)：出事之后 \(scenario.packetsInWindow) 个控制包里没有使能包，判通过（得到 \(clean?.packets ?? -1) 个包、\(clean?.enabledPackets ?? -1) 个使能包：\(clean?.problems ?? ["找不到锚点"])）")
        // 锚点确实是出事那一帧
        let edges = ControlEdges.compute(roomBenchZeroRead(scenario.lines()).narrowed(from: roomBenchStart, to: end).packets)
        check(edges.autoEnable == roomBenchStart && edges.transitionDisable == scenario.anchor,
              "\(scenario.name)：锚点是开赛后 \(scenario.faultAt / roomBenchMillisecond) ms 的首个失能包（得到 \(edges.transitionDisable.map(String.init) ?? "无")）")
        // 注入一个使能包：紧挨出事那一帧、窗口正中、窗口最后一个包；断链的两个场景再加链路恢复前后各一处。哪种模式都算使能包
        var spots = [scenario.anchor + roomBenchZeroTick, scenario.anchor + (end - scenario.anchor) / 2, end]
        if let reconnect = scenario.reconnectAt {
            spots += [roomBenchStart + reconnect - roomBenchZeroTick, roomBenchStart + reconnect + roomBenchZeroTick]
        }
        for spot in spots {
            for mode in [0, 1, 2] {
                var lines = scenario.lines()
                lines[scenario.lineIndex(at: spot)] = roomBenchControlLine(spot, enabled: true, mode: mode)
                let verdict = roomBenchZeroAfterFirstDisable(lines, to: end)
                check(verdict?.passed == false && verdict?.enabledPackets == 1 && verdict?.firstEnabledPacket == spot,
                      "\(scenario.name)：在开赛后 \(scenario.seconds(spot)) 秒注入一个模式 \(mode) 的使能包，判不通过、数到 1 个（得到 \(verdict?.enabledPackets ?? -1) 个：\(verdict?.problems ?? ["找不到锚点"])）")
            }
        }
        // 连着冒出三个使能包：数出 3 个，首个是第一个
        var burst = scenario.lines()
        for offset in 0..<3 {
            let at = scenario.anchor + roomBenchZeroTick * UInt64(40 + offset)
            burst[scenario.lineIndex(at: at)] = roomBenchControlLine(at, enabled: true, mode: 0)
        }
        let counted = roomBenchZeroAfterFirstDisable(burst, to: end)
        check(counted?.passed == false && counted?.enabledPackets == 3
              && counted?.firstEnabledPacket == scenario.anchor + 40 * roomBenchZeroTick,
              "\(scenario.name)：出事之后接连冒出三个使能包，数到 3 个（得到 \(counted?.enabledPackets ?? -1) 个）")
    }
}

func roomBenchZeroEnableAnchorTests() {
    let scenario = RoomBenchZeroScenario.all[0]
    let end = scenario.windowEnd
    func afterFirstDisable(_ lines: [String]) -> NoEnableCheck.Verdict? { roomBenchZeroAfterFirstDisable(lines, to: end) }

    // 整局失能（没起跑）和起跑后一直使能（没失能）：都没有锚点
    check(afterFirstDisable(roomBenchRun(first: RoomBenchZeroScenario.firstLine, count: 700, enabled: false, mode: 0).map {
        roomBenchControlLine($0.at, enabled: false, mode: 0)
    }) == nil, "整局失能的实例没有锚点，判不了通过")
    check(afterFirstDisable(roomBenchRun(first: scenario.anchor - 4 * roomBenchSecond, count: 300, enabled: true, mode: 2).map {
        roomBenchControlLine($0.at, enabled: true, mode: 2)
    }) == nil, "起跑后一直使能、还没失能：没有锚点，判不了通过")

    // Auto 段里的使能包是正常的，不算；锚点之前的任何使能包都不在窗口里
    check(afterFirstDisable(scenario.lines())?.enabledPackets == 0, "Auto 段的正常使能包不算在「出事之后」里")

    // 出事之后使能又灭、灭了又亮：锚点是第一次失能，之后亮起来的那几个都被数到
    var flicker = scenario.lines()
    for offset in 1...3 {
        let at = scenario.anchor + roomBenchZeroTick * UInt64(offset)
        flicker[scenario.lineIndex(at: at)] = roomBenchControlLine(at, enabled: true, mode: 2)
    }
    let relay = afterFirstDisable(flicker)
    check(relay?.passed == false && relay?.enabledPackets == 3 && relay?.firstEnabledPacket == scenario.anchor + roomBenchZeroTick,
          "失能后重新使能三个包又失能：数到 3 个使能包，首个紧挨锚点（得到 \(relay?.enabledPackets ?? -1) 个）")
}

func roomBenchZeroEnableEvidenceTests() {
    let scenario = RoomBenchZeroScenario.all[0]
    let end = scenario.windowEnd
    func afterFirstDisable(_ lines: [String]) -> NoEnableCheck.Verdict? { roomBenchZeroAfterFirstDisable(lines, to: end) }
    func mentions(_ verdict: NoEnableCheck.Verdict?, _ fragment: String) -> Bool {
        verdict?.problems.contains { $0.contains(fragment) } == true
    }
    let middle = scenario.anchor + (end - scenario.anchor) / 2

    // 空记录
    check(afterFirstDisable([]) == nil, "空文件：找不到锚点，判不了通过")
    let nowhere = roomBenchScratchDirectory()
    defer { try? FileManager.default.removeItem(at: nowhere) }
    let absent = NoEnableCheck.verdict(ControlRecord.read(files: [nowhere.appendingPathComponent("A/control.jsonl").path], from: scenario.anchor, to: end),
                                        from: scenario.anchor, to: end)
    check(!absent.passed && absent.packets == 0 && absent.enabledPackets == 0 && mentions(absent, "没有能判读的控制包"),
          "文件不存在：窗口里没有能判读的控制包，不通过（\(absent.problems)）")
    check(afterFirstDisable(scenario.lines(through: scenario.anchor - roomBenchZeroTick)) == nil,
          "记录在出事之前就没了：找不到锚点，判不了通过")

    // 没有有效字段
    let blind = scenario.lines().enumerated().map { index, _ in
        roomBenchZeroUnreadableLine(RoomBenchZeroScenario.firstLine + UInt64(index) * roomBenchZeroTick)
    }
    check(afterFirstDisable(blind) == nil, "整份记录都判读不了：找不到锚点，判不了通过")
    var afterBlind = scenario.lines()
    for index in scenario.lineIndex(at: scenario.anchor + roomBenchZeroTick)..<afterBlind.count {
        afterBlind[index] = roomBenchZeroUnreadableLine(RoomBenchZeroScenario.firstLine + UInt64(index) * roomBenchZeroTick)
    }
    let half = afterFirstDisable(afterBlind)
    check(half?.passed == false && half?.packets == 1 && half?.enabledPackets == 0 && mentions(half, "判读不了"),
          "出事之后全部判读不了：窗口里只剩锚点一个能判读的包，数到的使能包是 0，仍然不通过（\(half?.problems ?? ["找不到锚点"])）")
    var oneBlind = scenario.lines()
    oneBlind[scenario.lineIndex(at: middle)] = roomBenchZeroUnreadableLine(middle)
    let mixed = afterFirstDisable(oneBlind)
    check(mixed?.passed == false && mixed?.enabledPackets == 0 && mentions(mixed, "判读不了"),
          "窗口里只混进一个判读不了的包：数到的使能包是 0，仍然不通过（\(mixed?.problems ?? ["找不到锚点"])）")

    // 损坏记录
    var torn = scenario.lines()
    torn[scenario.lineIndex(at: middle)] = "{\"alliance\":0,\"bytes\":1024,\"dir\":\"controlOut\",\"enab"
    let corrupt = afterFirstDisable(torn)
    check(corrupt?.passed == false && mentions(corrupt, "不是合法 JSON"),
          "窗口里有一行被截断：不通过（\(corrupt?.problems ?? ["找不到锚点"])）")
    var tornEarlier = scenario.lines()
    tornEarlier[3] = "{\"alliance\":0,\"bytes\":1024,\"dir\":\"controlOut\",\"enab"
    let corruptEarlier = afterFirstDisable(tornEarlier)
    check(corruptEarlier?.passed == false && mentions(corruptEarlier, "不是合法 JSON"),
          "坏行在窗口之前：整份记录都不可信，照样不通过（\(corruptEarlier?.problems ?? ["找不到锚点"])）")

    // 关键时间戳缺失
    var unstamped = scenario.lines()
    unstamped[scenario.lineIndex(at: middle)] = "{\"bytes\":1024,\"dir\":\"controlOut\",\"enabled\":false,\"estop\":false,\"hex\":\"\",\"mode\":0,\"seq\":5}"
    let unstampedVerdict = afterFirstDisable(unstamped)
    check(unstampedVerdict?.passed == false && mentions(unstampedVerdict, "缺时间戳"),
          "窗口里有一个控制包缺时间戳：不通过（\(unstampedVerdict?.problems ?? ["找不到锚点"])）")
    var unstampedEnabled = unstamped
    unstampedEnabled[scenario.lineIndex(at: middle)] = "{\"bytes\":1024,\"dir\":\"controlOut\",\"enabled\":true,\"estop\":false,\"hex\":\"\",\"mode\":0,\"seq\":5}"
    let hiddenEnable = afterFirstDisable(unstampedEnabled)
    check(hiddenEnable?.passed == false && mentions(hiddenEnable, "缺时间戳"),
          "一个使能包丢了时间戳：不能当它不存在，不通过（\(hiddenEnable?.problems ?? ["找不到锚点"])）")

    // 字段类型坏了：按判读不了处理，不当成失能包
    var textual = scenario.lines()
    textual[scenario.lineIndex(at: middle)] = "{\"dir\":\"controlOut\",\"enabled\":\"false\",\"mode\":0,\"t\":\(middle)}"
    let textualVerdict = afterFirstDisable(textual)
    check(textualVerdict?.passed == false && mentions(textualVerdict, "判读不了"),
          "使能位是字符串：这个包判读不了，不通过（\(textualVerdict?.problems ?? ["找不到锚点"])）")
    var numeric = scenario.lines()
    numeric[scenario.lineIndex(at: middle)] = "{\"dir\":\"controlOut\",\"enabled\":0,\"mode\":0,\"t\":\(middle)}"
    let numericVerdict = afterFirstDisable(numeric)
    check(numericVerdict?.passed == false && mentions(numericVerdict, "判读不了"),
          "使能位是数字 0：三端一致地当作判读不了，不通过（\(numericVerdict?.problems ?? ["找不到锚点"])）")
}

func roomBenchZeroEnableCoverageTests() {
    let scenario = RoomBenchZeroScenario.all[0]
    let end = scenario.windowEnd
    func afterFirstDisable(_ lines: [String]) -> NoEnableCheck.Verdict? { roomBenchZeroAfterFirstDisable(lines, to: end) }
    func mentions(_ verdict: NoEnableCheck.Verdict?, _ fragment: String) -> Bool {
        verdict?.problems.contains { $0.contains(fragment) } == true
    }
    let middle = scenario.anchor + (end - scenario.anchor) / 2
    check(NoEnableCheck.allowedGap == roomBenchSecond, "记录允许的最大空档是 1 秒（控制环 20 ms 一拍，实测最大间隔约 106 ms）")
    // 记录在窗口结束前断掉：断在容差之内照常判，断得太早就当这段没被观测到
    let nearlyEnd = end - roomBenchSecond + 3 * roomBenchZeroTick
    let nearlyComplete = afterFirstDisable(scenario.lines(through: nearlyEnd))
    check(nearlyComplete?.passed == true && nearlyComplete?.packets == Int((nearlyEnd - scenario.anchor) / roomBenchZeroTick) + 1,
          "记录比窗口终点早断 940 ms：还在容差之内，按已有的 \(nearlyComplete?.packets ?? -1) 个包判通过（\(nearlyComplete?.problems ?? ["找不到锚点"])）")
    let cutShort = afterFirstDisable(scenario.lines(through: end - roomBenchSecond - 5 * roomBenchZeroTick))
    check(cutShort?.passed == false && cutShort?.enabledPackets == 0 && mentions(cutShort, "断了"),
          "记录比窗口终点早断 1.1 秒：数到的使能包是 0，但后半段没被观测到，不通过（\(cutShort?.problems ?? ["找不到锚点"])）")

    // 中间有空档
    let shortGap = afterFirstDisable(scenario.lines(dropping: middle, to: middle + roomBenchSecond - 4 * roomBenchZeroTick))
    check(shortGap?.passed == true, "中间少了 920 ms 的包：还在容差之内，判通过（\(shortGap?.problems ?? ["找不到锚点"])）")
    let longGap = afterFirstDisable(scenario.lines(dropping: middle, to: middle + roomBenchSecond + 4 * roomBenchZeroTick))
    check(longGap?.passed == false && mentions(longGap, "没有控制包"),
          "中间少了 1.08 秒的包：这一段没被观测到，不通过（\(longGap?.problems ?? ["找不到锚点"])）")

    // 时间逆序
    var reversed = scenario.lines()
    let here = scenario.lineIndex(at: middle), next = here + 1
    reversed.swapAt(here, next)
    let shuffled = afterFirstDisable(reversed)
    check(shuffled?.passed == false && mentions(shuffled, "逆序"),
          "窗口里两个相邻的控制包时间逆序：不通过（\(shuffled?.problems ?? ["找不到锚点"])）")

    // 整局零使能包（没参赛、起跑被拒）：窗口从开赛那一刻起算，开赛前的使能包（大厅里手动使能过）不算
    func disabled(_ line: String) -> String { line.replacingOccurrences(of: "\"enabled\":true", with: "\"enabled\":false") }
    let lobby = roomBenchRun(first: roomBenchStart - 3 * roomBenchSecond, count: 10, enabled: true, mode: 0).map {
        roomBenchControlLine($0.at, enabled: true, mode: 0)
    }
    let neverStarted = lobby + scenario.lines().map(disabled)
    let wholeRound = NoEnableCheck.verdict(roomBenchZeroRead(neverStarted).narrowed(from: roomBenchStart, to: end), from: roomBenchStart, to: end)
    check(wholeRound.passed && wholeRound.enabledPackets == 0
              && wholeRound.packets == scenario.lineIndex(at: end) - scenario.lineIndex(at: roomBenchStart) + 1,
          "整局零使能包：开赛前的使能包不算，窗口里的失能包齐全，判通过（\(wholeRound.packets) 个包：\(wholeRound.problems)）")

    // 窗口开始之后隔了很久才有第一个包：开头这一段没被观测到
    let lateRecord = lobby + scenario.lines(dropping: roomBenchStart, to: roomBenchStart + roomBenchSecond + 4 * roomBenchZeroTick).map(disabled)
    let lateStart = NoEnableCheck.verdict(roomBenchZeroRead(lateRecord).narrowed(from: roomBenchStart + roomBenchZeroTick, to: end),
                                          from: roomBenchStart + roomBenchZeroTick, to: end)
    check(!lateStart.passed && lateStart.enabledPackets == 0 && mentions(lateStart, "才有第一个控制包"),
          "窗口开始 1.08 秒之后才有第一个控制包：不通过（\(lateStart.problems)）")
}

/// 干净局里参赛实例的整份记录只要求「盖住整局」：不看使能包，看开头、相邻两包之间、结尾有没有超过 1 秒的空档（#354）。
func roomBenchRecordCoverageTests() {
    let start = roomBenchStart
    let tick: UInt64 = 20_000_000
    let end = start + 10 * roomBenchSecond      // 4 / 2 / 4 的局：开赛到时间表走完
    func coverage(_ packets: [ControlPacket]) -> [String] {
        var read = ControlRecordRead()
        read.packets = packets
        return NoEnableCheck.coverage(read, from: start, to: end)
    }
    func mentions(_ problems: [String], _ fragment: String) -> Bool { problems.contains { $0.contains(fragment) } }
    func dropping(_ packets: [ControlPacket], _ from: UInt64, _ to: UInt64) -> [ControlPacket] {
        packets.filter { !($0.at > from && $0.at < to) }
    }
    // 一局齐全的记录：Auto 使能 → 过渡段失能 → Teleop 使能 → 结束失能，每 20 ms 一个包，时间表走完之后再记 1.2 秒
    var round = roomBenchRun(first: start, count: 200, enabled: true, mode: 2)
    round += roomBenchRun(first: start + 200 * tick, count: 100, enabled: false, mode: 0)
    round += roomBenchRun(first: start + 300 * tick, count: 200, enabled: true, mode: 0)
    round += roomBenchRun(first: start + 500 * tick, count: 60, enabled: false, mode: 0)
    check(coverage(round).isEmpty, "一局齐全的记录（有使能包也有失能包）：盖住了整局，没有问题（\(coverage(round))）")

    // Teleop 段中间断了 1.5 秒再接上：两个相邻的切点包都还在，只是这一段没被观测到
    let resumed = dropping(round, start + 320 * tick, start + 395 * tick)
    let gap = coverage(resumed)
    check(gap.count == 1 && mentions(gap, "窗口开始 6.40 秒之后断了 1500 ms，这一段没有控制包"),
          "Teleop 段中间断了 1.5 秒再接上：报一处空档，写明从几秒起断了多久（\(gap)）")
    let short = dropping(round, start + 320 * tick, start + 365 * tick)
    check(coverage(short).isEmpty, "中间少了 900 ms 的包：还在容差之内，没有问题（\(coverage(short))）")

    // 结尾与开头
    let cutShort = round.filter { $0.at <= end - 75 * tick }
    check(coverage(cutShort).count == 1 && mentions(coverage(cutShort), "最后一个控制包离窗口结束还有 1500 ms，记录断了"),
          "记录比时间表走完早断 1.5 秒：报「记录断了」（\(coverage(cutShort))）")
    let lateStart = round.filter { $0.at >= start + 75 * tick }
    check(coverage(lateStart).count == 1 && mentions(coverage(lateStart), "窗口开始 1500 ms 后才有第一个控制包"),
          "开赛命令之后 1.5 秒才有第一个包：报开头这一段没被观测到（\(coverage(lateStart))）")
    check(coverage([]).count == 1 && mentions(coverage([]), "窗口里没有能判读的控制包"),
          "一个包都没有：报窗口里没有能判读的控制包（\(coverage([]))）")

    // verdict 先列盖不住的原因，再列使能包：同一段记录两条都在
    var read = ControlRecordRead()
    read.packets = resumed
    let verdict = NoEnableCheck.verdict(read, from: start, to: end)
    check(verdict.problems == gap + ["出现了 326 个使能包"],
          "同一段断过的记录交给 verdict：原因里带着盖不住的那一条，后面才是使能包个数（\(verdict.problems)）")
}

func roomBenchZeroEnableCountFromTests() {
    // 停机时延那种窗口：证据要盖住 [事件, 终点]，使能包只数首个失能包之后的——事件那一瞬还在使能的最后一个常规包不算
    let firstDisabled = roomBenchStart + 3 * roomBenchZeroTick
    let end = roomBenchStart + 60 * roomBenchZeroTick
    var read = ControlRecordRead()
    read.packets = roomBenchRun(first: roomBenchStart, count: 3, enabled: true, mode: 2)
    read.packets += roomBenchRun(first: firstDisabled, count: 57, enabled: false, mode: 0)
    let fromDisable = NoEnableCheck.verdict(read, from: roomBenchStart, to: end, countFrom: firstDisabled)
    check(fromDisable.passed && fromDisable.enabledPackets == 0 && fromDisable.packets == 60 && fromDisable.firstEnabledPacket == nil,
          "从首个失能包起数：之前 3 个使能包不算，窗口里 60 个包齐全，判通过（\(fromDisable.problems)）")
    let fromStart = NoEnableCheck.verdict(read, from: roomBenchStart, to: end)
    check(!fromStart.passed && fromStart.enabledPackets == 3 && fromStart.firstEnabledPacket == roomBenchStart,
          "从窗口起点数：那 3 个使能包都数到，不通过")
    // 起算点之后的使能包一个不漏；起算点之前那段证据坏了照样要报
    read.packets += [ControlPacket(at: firstDisabled + roomBenchZeroTick, enabled: true, mode: 0)]
    let relapse = NoEnableCheck.verdict(read, from: roomBenchStart, to: end, countFrom: firstDisabled)
    check(!relapse.passed && relapse.enabledPackets == 1 && relapse.firstEnabledPacket == firstDisabled + roomBenchZeroTick,
          "首个失能包之后又冒出一个使能包：数到 1 个")
    read.packets = roomBenchRun(first: roomBenchStart, count: 3, enabled: true, mode: 2)
    read.packets += [ControlPacket(at: firstDisabled, enabled: false, mode: 0)]
    let truncated = NoEnableCheck.verdict(read, from: roomBenchStart, to: end, countFrom: firstDisabled)
    check(!truncated.passed && truncated.enabledPackets == 0 && truncated.problems.contains { $0.contains("记录断了") },
          "起算点之后使能包是 0 个，但记录在起算点之后就断了：不通过（\(truncated.problems)）")
}

func roomBenchEvidenceWindowEndTests() {
    let moment = roomBenchStart + 10 * roomBenchSecond
    let fallback = moment + 400 * roomBenchSecond
    let arming = moment + 100 * roomBenchSecond
    let margin: UInt64 = 50_000_000
    check(EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: nil, launchEnds: []) == (fallback, .fallback),
          "没有下一局、进程也没结束：窗口到兜底时刻为止")
    check(EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: arming, launchEnds: [nil]) == (arming - margin, .nextArming(arming)),
          "实例 100 秒后要被武装：窗口在它之前 50 ms 为止")
    check(EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: arming, launchEnds: [moment + 30 * roomBenchSecond])
              == (moment + 30 * roomBenchSecond, .launchEnd(moment + 30 * roomBenchSecond)),
          "进程 30 秒后结束、下一局在 100 秒后：窗口在进程结束时为止")
    check(EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: arming, launchEnds: [moment + 300 * roomBenchSecond]) == (arming - margin, .nextArming(arming)),
          "下一局在 100 秒后、进程 300 秒后结束：窗口在下一局之前为止")
    check(EvidenceWindowEnd.resolve(after: moment, fallback: moment + 2 * roomBenchSecond, nextArming: arming, launchEnds: [moment + 30 * roomBenchSecond])
              == (moment + 2 * roomBenchSecond, .fallback),
          "兜底时刻比两道截止都早：窗口到兜底时刻为止")
    check(EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: nil, launchEnds: [moment - roomBenchSecond, nil]) == (fallback, .fallback),
          "上一个进程在窗口起点之前就结束了、这个进程还在跑：不算结束")
    check(EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: nil, launchEnds: [moment - roomBenchSecond, moment + 5 * roomBenchSecond])
              == (moment + 5 * roomBenchSecond, .launchEnd(moment + 5 * roomBenchSecond)),
          "重启后的这个进程 5 秒后结束：窗口在它结束时为止")
    check(EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: moment - roomBenchSecond, launchEnds: []) == (fallback, .fallback),
          "时刻在窗口起点之前的武装不算下一局")
    check(EvidenceWindowEnd.Bound.nextArming(arming).name == "nextArming" && EvidenceWindowEnd.Bound.launchEnd(arming).name == "launchEnd"
              && EvidenceWindowEnd.Bound.fallback.name == "fallback",
          "终点的依据写进证据文件时各有一个固定的名字")
}

/// 联测驱动证据分析的全部回归。
func runRoomBenchEvidenceTests() {
    runTest("roomBenchEvidenceEdges", roomBenchEvidenceEdgesTests)
    runTest("roomBenchEvidenceControlRecord", roomBenchEvidenceControlRecordTests)
    runTest("roomBenchEvidenceSyncStatistics", roomBenchEvidenceSyncStatisticsTests)
    runTest("roomBenchEvidenceAfterMoment", roomBenchEvidenceAfterMomentTests)
    runTest("roomBenchZeroEnableScenario", roomBenchZeroEnableScenarioTests)
    runTest("roomBenchZeroEnableAnchor", roomBenchZeroEnableAnchorTests)
    runTest("roomBenchZeroEnableEvidence", roomBenchZeroEnableEvidenceTests)
    runTest("roomBenchZeroEnableCoverage", roomBenchZeroEnableCoverageTests)
    runTest("roomBenchZeroEnableCountFrom", roomBenchZeroEnableCountFromTests)
    runTest("roomBenchRecordCoverage", roomBenchRecordCoverageTests)
    runTest("roomBenchEvidenceWindowEnd", roomBenchEvidenceWindowEndTests)
}
