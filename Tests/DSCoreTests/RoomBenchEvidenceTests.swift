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
    // 大厅里的包排在这份记录的最前面（比场景的第一行还早），文件里的先后与时间先后一致
    let lobby = roomBenchRun(first: RoomBenchZeroScenario.firstLine - 3 * roomBenchSecond, count: 10, enabled: true, mode: 0).map {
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

// MARK: 停机时延窗口的起点

func roomBenchLatencyStartTests() {
    let handled = roomBenchStart + 5 * roomBenchZeroTick
    let nextPacket = handled + 17 * roomBenchZeroTick   // 实例处理命令时同步发出的失能包比 tDone 早一点，下一个常规包要到这儿才来
    check(LatencyStart.countFrom(after: .handled, at: handled, firstDisabled: nextPacket) == handled,
          "命令类事件：从处理完那一刻数起，不等首个失能包")
    check(LatencyStart.countFrom(after: .firstDisabled, at: handled, firstDisabled: nextPacket) == nextPacket,
          "外部计时的事件：从事件之后的首个失能包数起，这之前照常发出的使能包是正当的")
    check(LatencyStart.countFrom(after: .firstDisabled, at: handled, firstDisabled: nil) == nil
              && LatencyStart.countFrom(after: .handled, at: handled, firstDisabled: nil) == handled,
          "事件之后没有失能包：外部计时的交回调用方另判，命令类的照常从处理完那一刻数起")
    check(LatencyStart.After(rawValue: "handled") == .handled && LatencyStart.After(rawValue: "firstDisabled") == .firstDisabled
              && LatencyStart.After(rawValue: "soon") == nil,
          "证据文件里的两个词与种类一一对应，别的词不认")

    // 处理完之后、下一个常规包之前塞进一个使能包：实跑负对照 forged-enable-after-abort 落空的那一段
    var read = ControlRecordRead()
    read.packets = roomBenchRun(first: roomBenchStart, count: 3, enabled: true, mode: 2)
    read.packets += [ControlPacket(at: handled - roomBenchZeroTick, enabled: false, mode: 2)]      // 处理命令时同步发出的失能包
    read.packets += [ControlPacket(at: handled + 8 * roomBenchZeroTick, enabled: true, mode: 0)]   // 塞进来的
    read.packets += roomBenchRun(first: nextPacket, count: 40, enabled: false, mode: 0)
    let end = nextPacket + 39 * roomBenchZeroTick
    let after = AfterMoment.compute(handled, in: read.packets)
    check(after.firstDisabled == nextPacket && after.enabledAfterFirstDisable == 0,
          "按「事件之后的首个失能包」找：同步发出的那个失能包比事件时刻早，不算；塞进来的使能包在它之前，也不数（修复前就是这样放过的）")
    let strict = NoEnableCheck.verdict(read, from: handled, to: end,
                                       countFrom: LatencyStart.countFrom(after: .handled, at: handled, firstDisabled: after.firstDisabled))
    check(!strict.passed && strict.enabledPackets == 1 && strict.firstEnabledPacket == handled + 8 * roomBenchZeroTick,
          "命令类事件从处理完那一刻数起：那一段里的使能包数到，不通过（\(strict.problems)）")
    let lenient = NoEnableCheck.verdict(read, from: handled, to: end,
                                        countFrom: LatencyStart.countFrom(after: .firstDisabled, at: handled, firstDisabled: after.firstDisabled))
    check(lenient.passed && lenient.enabledPackets == 0,
          "外部计时的事件照旧从首个失能包数起：事件那一瞬之后、失能之前的使能包是正当的（\(lenient.problems)）")
}

// MARK: 证据窗口的终点（#373）

func roomBenchEvidenceWindowEndTests() {
    let moment = roomBenchStart + 10 * roomBenchSecond
    let fallback = moment + 400 * roomBenchSecond
    let arming = moment + 100 * roomBenchSecond
    let observed: (at: UInt64, basis: EvidenceWindowEnd.Basis)? = (arming, .observed)
    func resolve(_ next: (at: UInt64, basis: EvidenceWindowEnd.Basis)?, _ launchEnds: [UInt64?], fallback to: UInt64 = fallback) -> (at: UInt64, bound: EvidenceWindowEnd.Bound) {
        EvidenceWindowEnd.resolve(after: moment, fallback: to, nextArming: next, launchEnds: launchEnds)
    }
    check(resolve(nil, []) == (fallback, .fallback), "没有下一局、进程也没结束：窗口到兜底时刻为止")
    check(resolve(observed, [nil]) == (arming, .nextArming(at: arming, basis: .observed)),
          "实例 100 秒后被武装：窗口到它被武装那一刻为止（两端都算在内），不再提前 50 ms 收尾")
    check(resolve((arming, .startCommand), []) == (arming, .nextArming(at: arming, basis: .startCommand)),
          "武装时刻只能取到开赛命令时终点相同，依据记成 startCommand")
    check(resolve(observed, [moment + 30 * roomBenchSecond]) == (moment + 30 * roomBenchSecond, .launchEnd(moment + 30 * roomBenchSecond)),
          "进程 30 秒后结束、下一局在 100 秒后：窗口在进程结束时为止")
    check(resolve(observed, [moment + 300 * roomBenchSecond]) == (arming, .nextArming(at: arming, basis: .observed)),
          "下一局在 100 秒后、进程 300 秒后结束：窗口到下一局武装为止")
    check(resolve(observed, [moment + 30 * roomBenchSecond], fallback: moment + 2 * roomBenchSecond) == (moment + 2 * roomBenchSecond, .fallback),
          "兜底时刻比两道截止都早：窗口到兜底时刻为止")
    check(resolve(nil, [moment - roomBenchSecond, nil]) == (fallback, .fallback), "上一个进程在窗口起点之前就结束了、这个进程还在跑：不算结束")
    check(resolve(nil, [moment - roomBenchSecond, moment + 5 * roomBenchSecond]) == (moment + 5 * roomBenchSecond, .launchEnd(moment + 5 * roomBenchSecond)),
          "重启后的这个进程 5 秒后结束：窗口在它结束时为止")
    check(resolve((moment, .observed), []) == (fallback, .fallback), "武装时刻不晚于窗口起点的不算下一局")
    check(resolve((fallback + 1, .observed), []) == (fallback, .fallback), "武装时刻比兜底时刻还晚：窗口到兜底时刻为止")
    check(resolve(observed, [arming]) == (arming, .nextArming(at: arming, basis: .observed)) && resolve(observed, [arming - 1]) == (arming - 1, .launchEnd(arming - 1)),
          "进程恰好在武装那一刻结束：算到下一次武装；早 1 纳秒结束就算进程结束")

    // 停机时延窗口：兜底（事件之后 30 秒）不能抢在下一次武装前面。房主异常退出后成员等 30 秒才退出房间，下一局在那之后才武装
    let thirty = moment + 30 * roomBenchSecond
    func latencyEnd(_ next: (at: UInt64, basis: EvidenceWindowEnd.Basis)?, _ launchEnds: [UInt64?]) -> (at: UInt64, bound: EvidenceWindowEnd.Bound) {
        EvidenceWindowEnd.latencyEnd(after: moment, horizon: 30 * roomBenchSecond, nextArming: next, launchEnds: launchEnds)
    }
    check(latencyEnd((thirty + 108_627_000, .observed), []) == (thirty + 108_627_000, .nextArming(at: thirty + 108_627_000, basis: .observed)),
          "下一次武装在兜底之后 108.6 ms：窗口到武装那一刻为止，不在兜底处提前收尾")
    check(latencyEnd(nil, []) == (thirty, .fallback), "没有下一次武装、进程也没结束：往后看 30 秒")
    check(latencyEnd((thirty + 108_627_000, .observed), [thirty + 50_000_000]) == (thirty + 50_000_000, .launchEnd(thirty + 50_000_000)),
          "进程在兜底之后、下一次武装之前结束：窗口在进程结束时为止")
    check(latencyEnd((moment, .observed), []) == (thirty, .fallback), "武装时刻不晚于窗口起点的不算下一次武装：照旧往后看 30 秒")
    check(EvidenceWindowEnd.Bound.nextArming(at: arming, basis: .observed).name == "nextArming" && EvidenceWindowEnd.Bound.launchEnd(arming).name == "launchEnd"
              && EvidenceWindowEnd.Bound.fallback.name == "fallback",
          "终点的依据写进证据文件时各有一个固定的名字")
    check(EvidenceWindowEnd.Bound.nextArming(at: arming, basis: .observed).basisName == "observed"
              && EvidenceWindowEnd.Bound.nextArming(at: arming, basis: .startCommand).basisName == "startCommand"
              && EvidenceWindowEnd.Bound.launchEnd(arming).basisName == nil && EvidenceWindowEnd.Bound.fallback.basisName == nil,
          "止于下一次武装时写明武装时刻的依据（observed / startCommand），别的终点没有这一项")

    // 终点落在武装时刻上，连着控制包记录一起看：原先漏检的那一段（武装前 50 ms 到武装之间）现在在窗口里
    let directory = roomBenchScratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    func verdict(_ enabled: UInt64...) -> NoEnableCheck.Verdict {
        var lines: [(at: UInt64, enabled: Bool)] = []
        var at = moment
        while at <= arming + roomBenchSecond {
            lines.append((at, false))
            at += roomBenchZeroTick
        }
        lines += enabled.map { ($0, true) }
        let path = directory.appendingPathComponent("record-\(lines.count)-\(enabled.first ?? 0).jsonl")
        try? lines.sorted { $0.at < $1.at }.map { roomBenchControlLine($0.at, enabled: $0.enabled, mode: 0) }.joined(separator: "\n")
            .write(toFile: path.path, atomically: true, encoding: .utf8)
        let end = resolve(observed, [])
        return NoEnableCheck.verdict(ControlRecord.read(files: [path.path], from: moment, to: end.at), from: moment, to: end.at)
    }
    let clean = verdict()
    check(clean.passed && clean.enabledPackets == 0, "到武装那一刻为止全是失能包：通过（\(clean.problems)）")
    for (name, at) in [("武装前 49 ms", arming - 49_000_000), ("武装前 1 ms", arming - 1_000_000), ("武装前 20 ms", arming - 20_000_000), ("武装那一刻", arming)] {
        let injected = verdict(at)
        check(!injected.passed && injected.enabledPackets == 1 && injected.firstEnabledPacket == at && injected.problems == ["出现了 1 个使能包"],
              "使能包落在\(name)：在窗口里，不通过（数到 \(injected.enabledPackets) 个：\(injected.problems)）")
    }
    let afterwards = verdict(arming + 1_000_000)
    check(afterwards.passed && afterwards.enabledPackets == 0 && afterwards.packets == clean.packets,
          "使能包落在武装后 1 ms：在窗口之外（武装之后是下一局的倒数，不属于这一段窗口），这段照常通过（\(afterwards.problems)）")
    let commandBasis = EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: (arming, .startCommand), launchEnds: [])
    check(commandBasis.at == arming, "更早的证据没有武装时刻：终点取到开赛命令那一刻，命令之后到武装之间的包判不了（依据 startCommand）")

    // 下一次武装怎么找：按局的先后，第一个把它列为参赛者的局
    let first: EvidenceWindowEnd.RoundArming = (startedAt: moment + 50 * roomBenchSecond, participants: ["H", "A"], armed: ["H": moment + 50 * roomBenchSecond + 3_000_000])
    let second: EvidenceWindowEnd.RoundArming = (startedAt: moment + 60 * roomBenchSecond, participants: ["H", "B"], armed: ["H": moment + 60 * roomBenchSecond + 2_000_000, "B": 0])
    let third: EvidenceWindowEnd.RoundArming = (startedAt: moment + 70 * roomBenchSecond, participants: ["H", "A", "B", "C"], armed: [:])
    let earlier: EvidenceWindowEnd.RoundArming = (startedAt: moment - roomBenchSecond, participants: ["A"], armed: ["A": moment])
    // 写成「时刻（相对窗口起点）|依据」便于比较；没有下一次武装是 nil
    func next(_ instance: String, _ rounds: [EvidenceWindowEnd.RoundArming], after: UInt64 = moment) -> String {
        EvidenceWindowEnd.nextArming(rounds: rounds, instance: instance, after: after).map { "\($0.at - moment)|\($0.basis)" } ?? "nil"
    }
    check(next("A", [earlier, first, second, third]) == "\(first.startedAt - moment)|startCommand",
          "A 参加的下一局没记它的武装时刻：取那一局的开赛命令（依据 startCommand），不越过它去用更后面记了的局")
    check(next("H", [earlier, first, second, third]) == "\((first.armed["H"] ?? 0) - moment)|observed", "H 在下一局记了武装时刻：取它（依据 observed）")
    check(next("B", [earlier, first, second, third]) == "\(second.startedAt - moment)|startCommand", "B 没参加第一局：下一局是第二局；武装时刻是 0（没观察到）不采信，取开赛命令")
    check(next("C", [first, second, third]) == "\(third.startedAt - moment)|startCommand", "C 只在第三局参赛：下一局是第三局，整个 tArmed 是空的照样取开赛命令")
    check(next("C", [first, second]) == "nil", "后面的局都不参赛：没有下一次武装")
    check(next("A", [first, second, third], after: first.startedAt + 1) == "\(third.startedAt - moment)|startCommand",
          "窗口起点在第一局开赛命令之后：第一局不算下一局（得到 \(next("A", [first, second, third], after: first.startedAt + 1))）")
    check(next("A", [earlier]) == "nil", "只有更早的局：没有下一次武装")
}

// MARK: 严格取值与证据文件的读取（#374）
// 离线重算读的几份证据文件是外部输入。这里拿手写的 JSON 逐条验：读得对、坏类型不被当成好数据、对不上的地方都列成问题，
// 而且任何输入都不越界、不强解包、不溢出。时间戳取自 2026-12-20 那轮 5A 的量级。

/// 把一段 JSON 字面量解析成 Any?（外面套一层数组，标量才过得了 JSONSerialization）。
private func roomBenchValue(_ json: String) -> Any? {
    guard let data = "[\(json)]".data(using: .utf8), let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
    return array.first
}

private let roomBenchCleanup = """
{"beganAt":121538424309291,"endedAt":121538600000000,"exits":{"A#1":{"exitedDuringScenario":false},"H#1":{"exitedDuringScenario":true,"status":9},"H#2":{"exitedDuringScenario":true}},"launchDirectories":{"A":["/evidence/A"],"B":["/evidence/B"],"C":["/evidence/C"],"H":["/evidence/H","/evidence/H-2"]},"launchEnds":{"A":[121538574651333],"B":[121538499483875],"C":[121538424342083],"H":[121494569690125,121529971818750]}}
"""

private func roomBenchRoundLine(label: String = "clean-1") -> String {
    "{\"auto\":4,\"item\":\"2P-1.9\",\"label\":\"\(label)\",\"participants\":[\"H\",\"A\",\"B\"],\"teleop\":4,\"transition\":2,\"tStartAt\":121263586162707,\"tStartCommand\":121258586428791}"
}

/// 测试样本里的 cleanup.json，带着类型的几层字典，方便改一处。
private struct RoomBenchCleanupSample {
    var root: [String: Any]
    var launchDirectories: [String: Any] {
        get { root["launchDirectories"] as! [String: Any] }
        set { root["launchDirectories"] = newValue }
    }
    var launchEnds: [String: Any] {
        get { root["launchEnds"] as! [String: Any] }
        set { root["launchEnds"] = newValue }
    }
    var exits: [String: Any] {
        get { root["exits"] as! [String: Any] }
        set { root["exits"] = newValue }
    }
}

/// 把 cleanup.json 的 JSON 改一处再读出来。
private func roomBenchLaunches(_ mutate: @escaping (inout RoomBenchCleanupSample) -> Void) -> (launches: EvidenceFiles.Launches, problems: [EvidenceProblem]) {
    guard let object = try? JSONSerialization.jsonObject(with: Data(roomBenchCleanup.utf8)) as? [String: Any] else {
        fatalError("测试样本不是合法的 JSON 对象")
    }
    var sample = RoomBenchCleanupSample(root: object)
    mutate(&sample)
    let text = String(data: try! JSONSerialization.data(withJSONObject: sample.root), encoding: .utf8)!
    return EvidenceFiles.launches(cleanupText: text)
}

private func roomBenchReconciled(_ mutate: @escaping (inout RoomBenchCleanupSample) -> Void) -> (launches: EvidenceFiles.Launches, problems: [EvidenceProblem]) {
    let (read, problems) = roomBenchLaunches(mutate)
    var launches = read
    let directories = ["A": ["A"], "B": ["B"], "C": ["C"], "H": ["H", "H-2"]]
    let reconciled = EvidenceFiles.reconcileLaunches(&launches, directories: directories)
    return (launches, problems + reconciled)
}

private func roomBenchMentions(_ problems: [EvidenceProblem], severity: EvidenceProblem.Severity, _ fragment: String) -> Bool {
    problems.contains { $0.severity == severity && ($0.rule.contains(fragment) || $0.detail.contains(fragment)) }
}

func roomBenchEvidenceValueTests() {
    func integer(_ json: String) -> UInt64? { EvidenceValue.unsignedInteger(roomBenchValue(json)) }
    check(integer("123") == 123 && integer("0") == 0 && integer("18446744073709551615") == UInt64.max, "非负整数：只认不带小数点的整数，64 位内的都读得出")
    check(integer("\"123\"") == nil && integer("true") == nil && integer("false") == nil, "非负整数：字符串、布尔值都不认")
    check(integer("-5") == nil && integer("1.5") == nil && integer("1.0") == nil && integer("1e3") == nil, "非负整数：负数、小数（哪怕值是整的）、带指数的写法都不认")
    check(integer("123456789012345678901234567890") == nil && integer("null") == nil && integer("[1]") == nil && integer("{}") == nil, "非负整数：超出 64 位、null、数组、对象都不认")

    func timestamp(_ json: String) -> UInt64? { EvidenceValue.timestamp(roomBenchValue(json)) }
    check(timestamp("121538574651333") == 121538574651333 && timestamp("9223372036854775807") == 9_223_372_036_854_775_807, "时间戳：64 位有符号范围内的非负整数")
    check(timestamp("9223372036854775808") == nil && timestamp("18446744073709551615") == nil && timestamp("-1") == nil && timestamp("true") == nil
              && timestamp("\"121538574651333\"") == nil && timestamp("121538574651333.0") == nil,
          "时间戳：2^63 及以上、负数、布尔值、数字字符串、带小数点的都不认")

    func flag(_ json: String) -> Bool? { EvidenceValue.flag(roomBenchValue(json)) }
    check(flag("true") == true && flag("false") == false, "布尔值：只认 JSON 的 true / false")
    check(flag("1") == nil && flag("0") == nil && flag("\"true\"") == nil && flag("null") == nil, "布尔值：数字 1 / 0、字符串、null 都不当布尔值用")

    func number(_ json: String) -> Double? { EvidenceValue.positiveNumber(roomBenchValue(json)) }
    check(number("200") == 200 && number("200.5") == 200.5, "有限的正数：整数与小数都读得出")
    check(number("0") == nil && number("-1") == nil && number("true") == nil && number("\"200\"") == nil && number("null") == nil, "有限的正数：零、负数、布尔值、字符串、null 都不认")

    check(EvidenceValue.describe(roomBenchValue("\"x\"")).hasPrefix("字符串") && EvidenceValue.describe(roomBenchValue("true")).hasPrefix("布尔值")
              && EvidenceValue.describe(roomBenchValue("1")).hasPrefix("数字") && EvidenceValue.describe(roomBenchValue("null")) == "null"
              && EvidenceValue.describe(nil) == "没有这一项" && EvidenceValue.describe(roomBenchValue("[1]")) == "数组",
          "「读到了什么」按类型写出来：字符串、布尔值、数字、null、缺失、数组各不相同")
}

func roomBenchEvidenceRoundsTests() {
    let lines = [roomBenchRoundLine(), roomBenchRoundLine(label: "clean-2").replacingOccurrences(of: "\"teleop\":4", with: "\"teleop\":9")]
    let good = EvidenceFiles.rounds(lines: lines)
    check(good.rounds.count == 2 && good.problems.isEmpty && good.rejectedLines == 0, "两行完好的局次记录：读出两局，没有问题")
    check(good.rounds.first == EvidenceFiles.Round(label: "clean-1", item: "2P-1.9", participants: ["H", "A", "B"], auto: 4, transition: 2, teleop: 4,
                                                   startCommand: 121258586428791, startAt: 121263586162707),
          "局次的每个字段按原样读出：标签、条目、参赛实例、三段时长、开赛命令时刻、统一开赛时刻")
    check(good.rounds.last?.teleop == 9 && good.rounds.last?.startAt == 121263586162707, "第二局的 Teleop 时长读到 9 秒")

    // 空行跳过，行号照原文件数
    let spaced = EvidenceFiles.rounds(lines: ["", roomBenchRoundLine(), "   ", "{not json", roomBenchRoundLine(label: "clean-2")])
    check(spaced.rounds.count == 2 && spaced.rejectedLines == 1 && spaced.problems.count == 1 && spaced.problems.first?.detail.contains("第 4 行") == true,
          "空行跳过、行号不变：第 4 行不是 JSON，只拒这一行（\(spaced.problems.map(\.detail))）")
    check(spaced.problems.first?.severity == .damaged && spaced.problems.first?.file == "rounds.jsonl", "读不出来的行记成 rounds.jsonl 的失败问题")

    // 必需字段坏了：整行不产出局次
    let broken: [(String, String, String)] = [
        ("没有 label", roomBenchRoundLine().replacingOccurrences(of: "\"label\":\"clean-1\",", with: ""), "没有 label"),
        ("label 不是字符串", roomBenchRoundLine().replacingOccurrences(of: "\"label\":\"clean-1\"", with: "\"label\":3"), "label 不是非空字符串"),
        ("没有 participants", "{\"auto\":4,\"label\":\"clean-1\",\"teleop\":4,\"transition\":2,\"tStartAt\":1,\"tStartCommand\":1}", "没有 participants"),
        ("参赛实例不认识", roomBenchRoundLine().replacingOccurrences(of: "[\"H\",\"A\",\"B\"]", with: "[\"H\",\"A\",\"X\"]"), "不是由 H / A / B / C 组成"),
        ("参赛实例不是数组", roomBenchRoundLine().replacingOccurrences(of: "[\"H\",\"A\",\"B\"]", with: "\"HAB\""), "不是由 H / A / B / C 组成"),
        ("参赛实例是空数组", roomBenchRoundLine().replacingOccurrences(of: "[\"H\",\"A\",\"B\"]", with: "[]"), "不是由 H / A / B / C 组成"),
        ("参赛实例重复", roomBenchRoundLine().replacingOccurrences(of: "[\"H\",\"A\",\"B\"]", with: "[\"H\",\"A\",\"A\"]"), "不是由 H / A / B / C 组成"),
        ("auto 超出上限", roomBenchRoundLine().replacingOccurrences(of: "\"auto\":4", with: "\"auto\":1000"), "auto 不是 1–999 的整数"),
        ("auto 是 0", roomBenchRoundLine().replacingOccurrences(of: "\"auto\":4", with: "\"auto\":0"), "auto 不是 1–999 的整数"),
        ("auto 是大整数（修复前在这里整数溢出崩溃）", roomBenchRoundLine().replacingOccurrences(of: "\"auto\":4", with: "\"auto\":9223372036854775807"), "auto 不是 1–999 的整数"),
        ("auto 是小数", roomBenchRoundLine().replacingOccurrences(of: "\"auto\":4", with: "\"auto\":4.5"), "auto 不是 1–999 的整数"),
        ("auto 是字符串", roomBenchRoundLine().replacingOccurrences(of: "\"auto\":4", with: "\"auto\":\"4\""), "auto 不是 1–999 的整数"),
        ("auto 是布尔值", roomBenchRoundLine().replacingOccurrences(of: "\"auto\":4", with: "\"auto\":true"), "auto 不是 1–999 的整数"),
        ("没有 transition", roomBenchRoundLine().replacingOccurrences(of: "\"transition\":2,", with: ""), "没有 transition"),
        ("teleop 是负数", roomBenchRoundLine().replacingOccurrences(of: "\"teleop\":4", with: "\"teleop\":-5"), "teleop 不是 1–999 的整数"),
        ("没有开赛命令时刻", roomBenchRoundLine().replacingOccurrences(of: ",\"tStartCommand\":121258586428791", with: ""), "没有 tStartCommand"),
        ("开赛命令时刻是字符串", roomBenchRoundLine().replacingOccurrences(of: "121258586428791", with: "\"abc\""), "tStartCommand 不是非负整数时间戳"),
        ("开赛命令时刻是数字字符串", roomBenchRoundLine().replacingOccurrences(of: "121258586428791", with: "\"121258586428791\""), "tStartCommand 不是非负整数时间戳"),
        ("开赛命令时刻超出 2^63", roomBenchRoundLine().replacingOccurrences(of: "121258586428791", with: "9223372036854775808"), "tStartCommand 不是非负整数时间戳"),
        ("开赛命令时刻大得离谱", roomBenchRoundLine().replacingOccurrences(of: "121258586428791", with: "123456789012345678901234567890"), "tStartCommand 不是非负整数时间戳"),
    ]
    for (name, line, fragment) in broken {
        let result = EvidenceFiles.rounds(lines: [roomBenchRoundLine(label: "ok"), line])
        check(result.rounds.count == 1 && result.rounds.first?.label == "ok" && result.rejectedLines == 1
                  && roomBenchMentions(result.problems, severity: .damaged, fragment),
              "\(name)：这一行不产出局次，记一条失败问题，写着「\(fragment)」（\(result.problems.map(\.detail))）")
    }

    // 可选字段坏了：局次照常产出，只记问题
    let badStart = EvidenceFiles.rounds(lines: [roomBenchRoundLine().replacingOccurrences(of: "\"tStartAt\":121263586162707", with: "\"tStartAt\":true")])
    check(badStart.rounds.count == 1 && badStart.rounds.first?.startAt == nil && badStart.rejectedLines == 0
              && roomBenchMentions(badStart.problems, severity: .damaged, "tStartAt 不是非负整数时间戳"),
          "统一开赛时刻是布尔值：局次照常产出、统一开赛时刻留空，记一条失败问题（\(badStart.problems.map(\.detail))）")
    let before = EvidenceFiles.rounds(lines: [roomBenchRoundLine().replacingOccurrences(of: "121263586162707", with: "1")])
    check(before.rounds.count == 1 && before.rounds.first?.startAt == nil && roomBenchMentions(before.problems, severity: .damaged, "统一开赛时刻晚于开赛命令"),
          "统一开赛时刻早于开赛命令：记失败问题，统一开赛时刻不采信（\(before.problems.map(\.detail))）")
    let absent = EvidenceFiles.rounds(lines: [roomBenchRoundLine().replacingOccurrences(of: ",\"tStartAt\":121263586162707", with: "")])
    check(absent.rounds.count == 1 && absent.rounds.first?.startAt == nil && absent.problems.isEmpty, "更早的证据没有统一开赛时刻：不算问题，留空")
    let twice = EvidenceFiles.rounds(lines: [roomBenchRoundLine(), roomBenchRoundLine()])
    check(twice.rounds.count == 2 && roomBenchMentions(twice.problems, severity: .damaged, "与第 1 行重复") && twice.rejectedLines == 0,
          "标签重复：两局都留着，记一条失败问题（\(twice.problems.map(\.detail))）")
    let nothing = EvidenceFiles.rounds(lines: [])
    check(nothing.rounds.isEmpty && nothing.problems.isEmpty, "空文件读出零局、零问题（「一局都没有」由调用方报）")

    // 武装时刻（#373）：有这一项就得对得上——只列参赛实例、每个参赛实例都有、在开赛命令之后、统一开赛时刻之前。更早的证据没有，不算问题
    func armed(_ json: String, label: String = "clean-1") -> String { String(roomBenchRoundLine(label: label).dropLast()) + ",\"tArmed\":" + json + "}" }
    let recorded = EvidenceFiles.rounds(lines: [armed("{\"H\":121258586429000,\"A\":121258586429400,\"B\":121258586429900}")])
    check(recorded.rounds.first?.armed == ["H": 121258586429000, "A": 121258586429400, "B": 121258586429900] && recorded.problems.isEmpty,
          "三个参赛实例的武装时刻原样读出，没有问题")
    let legacyRound = EvidenceFiles.rounds(lines: [roomBenchRoundLine()])
    check(legacyRound.rounds.first?.armed.isEmpty == true && legacyRound.problems.isEmpty, "更早的证据没有 tArmed：武装时刻是空的，不算问题")
    let rule = "tArmed 里有每个参赛实例的武装时刻"
    for (name, json, fragment) in [
        ("是字符串", "\"soon\"", "tArmed 是「实例名 → 武装时刻」"),
        ("是数组", "[121258586429000]", "tArmed 是「实例名 → 武装时刻」"),
        ("少一个参赛实例", "{\"H\":121258586429000,\"A\":121258586429400}", rule),
        ("是空对象", "{}", rule),
        ("有不参赛的实例", "{\"H\":121258586429000,\"A\":121258586429400,\"B\":121258586429900,\"C\":121258586429000}", rule),
        ("有不认识的实例", "{\"H\":121258586429000,\"A\":121258586429400,\"B\":121258586429900,\"X\":121258586429000}", rule),
        ("等于开赛命令", "{\"H\":121258586428791,\"A\":121258586429400,\"B\":121258586429900}", rule),
        ("早于开赛命令", "{\"H\":121258586428790,\"A\":121258586429400,\"B\":121258586429900}", rule),
        ("等于统一开赛时刻", "{\"H\":121263586162707,\"A\":121258586429400,\"B\":121258586429900}", rule),
        ("晚于统一开赛时刻", "{\"H\":121263586162708,\"A\":121258586429400,\"B\":121258586429900}", rule),
    ] {
        let result = EvidenceFiles.rounds(lines: [armed(json)])
        check(result.rounds.count == 1 && result.rejectedLines == 0 && roomBenchMentions(result.problems, severity: .damaged, fragment),
              "武装时刻\(name)：局次照常产出，记失败问题（\(result.problems.map(\.detail))）")
    }
    let partial = EvidenceFiles.rounds(lines: [armed("{\"H\":121258586429000,\"A\":\"soon\",\"B\":121258586429900}")])
    check(partial.rounds.first?.armed == ["H": 121258586429000, "B": 121258586429900] && partial.problems.count == 1
              && partial.problems.first?.detail.contains("A 读到 字符串「soon」") == true,
          "一个实例的武装时刻是字符串：只不采信它，别的照常读出（\(partial.problems.map(\.detail))）")
    let mixed = EvidenceFiles.rounds(lines: [armed("{\"H\":121258586429000,\"A\":121258586429400,\"B\":121258586429900}"), roomBenchRoundLine(label: "clean-2")])
    check(mixed.rounds.count == 2 && mixed.problems.count == 1 && roomBenchMentions(mixed.problems, severity: .damaged, "每一局都记了武装时刻")
              && mixed.problems.first?.detail.contains("第 2 行（clean-2）") == true,
          "记武装时刻的驱动写出的证据里有一局没有这一项：记失败问题（\(mixed.problems.map(\.detail))）")
}

func roomBenchEvidenceLaunchesTests() {
    let absent = EvidenceFiles.launches(cleanupText: nil)
    check(absent.launches == EvidenceFiles.Launches() && absent.problems.isEmpty && absent.launches.recordsEnds == false,
          "cleanup.json 不在：空记录，没有 launchEnds，也不算问题（调用方记未验证）")
    let unreadable = EvidenceFiles.launches(cleanupText: "{\"beganAt\":121538424309291,\"exits\":{\"A#1\"")
    check(unreadable.launches.unreadable && roomBenchMentions(unreadable.problems, severity: .damaged, "是合法的 JSON 对象") && unreadable.problems.count == 1,
          "cleanup.json 被截断：整个文件算读不出来，记一条失败问题（\(unreadable.problems.map(\.detail))）")

    let (good, noProblems) = roomBenchReconciled { _ in }
    check(noProblems.isEmpty && good.directories == ["A": ["A"], "B": ["B"], "C": ["C"], "H": ["H", "H-2"]]
              && good.ends == ["A": [121538574651333], "B": [121538499483875], "C": [121538424342083], "H": [121494569690125, 121529971818750]]
              && good.beganAt == 121538424309291 && good.endedAt == 121538600000000 && good.exitedInScenario == ["H#1", "H#2"] && good.recordsEnds && good.unreadableEnds.isEmpty,
          "完好的 cleanup.json：目录只取最后一段、结束时刻逐项读出、收尾开始与结束时刻、场景中退出的进程都对，没有问题")

    // #374 的原例：launchEnds.H 比证据目录少一项。修复前在这里按目录数硬取下标，越界崩溃
    let (short, shortProblems) = roomBenchReconciled { $0.launchEnds["H"] = [121494569690125] }
    check(short.ends["H"] == [121494569690125] && shortProblems.count == 1 && shortProblems.first?.severity == .unknown
              && shortProblems.first?.detail.contains("H 有 2 个证据目录，launchEnds.H 只有 1 项") == true,
          "launchEnds.H 只有 1 项、目录有 2 个：不崩溃，记一条未验证问题（\(shortProblems.map(\.detail))）")
    check(short.unreadableEnds == ["H"], "对不上的实例列为「结束时刻读不出来」")

    let (empty, emptyProblems) = roomBenchReconciled { $0.launchEnds["H"] = [Any]() }
    check(emptyProblems.count == 1 && emptyProblems.first?.detail.contains("launchEnds.H 只有 0 项") == true && empty.unreadableEnds == ["H"],
          "launchEnds.H 是空数组：未验证（\(emptyProblems.map(\.detail))）")
    let (longer, longerProblems) = roomBenchReconciled { $0.launchEnds["A"] = [121538574651333, 1] }
    check(longerProblems.count == 1 && longerProblems.first?.detail.contains("launchEnds.A 只有 2 项") == true && longer.unreadableEnds == ["A"],
          "launchEnds.A 比目录多一项：未验证（\(longerProblems.map(\.detail))）")
    for (name, key, absent) in [("A", "A", "launchEnds.A 没有这一项"), ("H", "H", "launchEnds.H 没有这一项")] {
        let (missing, problems) = roomBenchReconciled { $0.launchEnds.removeValue(forKey: key) }
        check(problems.count == 1 && problems.first?.severity == .unknown && problems.first?.detail.contains(absent) == true && missing.unreadableEnds == [key],
              "有 \(name) 的目录却没有 launchEnds.\(name)：未验证（\(problems.map(\.detail))）")
    }

    // 根不是对象 / 某个实例不是数组：这些是文件坏了，明确判失败，全部实例的结束时刻都当读不出来
    for (name, value, all) in [("数字", 5 as Any, true), ("字符串", "x" as Any, true), ("数组", [1, 2] as Any, true)] {
        let (root, problems) = roomBenchLaunches { $0.root["launchEnds"] = value }
        check(roomBenchMentions(problems, severity: .damaged, "launchEnds 是「实例名 → 结束时刻数组」")
                  && (root.unreadableEnds == Set(EvidenceFiles.instances)) == all && root.recordsEnds,
              "launchEnds 根是\(name)：记失败问题，四个实例的结束时刻都读不出来（\(problems.map(\.detail))）")
    }
    for (name, value) in [("数字", 121538574651333 as Any), ("对象", ["0": 1] as Any), ("字符串", "none" as Any)] {
        let (instance, problems) = roomBenchLaunches { $0.launchEnds["A"] = value }
        check(roomBenchMentions(problems, severity: .damaged, "A 不是数组") && instance.unreadableEnds == ["A"],
              "launchEnds.A 是\(name)：记失败问题，A 的结束时刻读不出来（\(problems.map(\.detail))）")
    }
    let unknown = roomBenchLaunches { $0.launchEnds["D"] = [1] }
    check(roomBenchMentions(unknown.problems, severity: .damaged, "不认识的实例") && unknown.launches.ends["D"] == nil,
          "launchEnds 里有不认识的实例 D：记失败问题，不采信（\(unknown.problems.map(\.detail))）")

    // 数组里的元素：null 是「没记下」，别的坏类型都读不出来。都记未验证，都不崩溃。
    // 超出 64 位的数 JSON 解析出来是小数（系统框架没法按整数存），所以样本直接给一个小数
    for (name, value) in [("字符串", "\"121538574651333\"" as Any), ("布尔值", true as Any), ("负数", -1 as Any), ("小数", 121538574651333.5 as Any),
                          ("超出 64 位", NSNumber(value: 1.2345678901234568e29)), ("超出有符号 64 位", UInt64(9_223_372_036_854_775_808)),
                          ("2^63 − 1", 9_223_372_036_854_775_807 as Any)] {
        let (element, problems) = roomBenchLaunches { $0.launchEnds["A"] = [value] }
        let expected: UInt64? = name == "2^63 − 1" ? 9_223_372_036_854_775_807 : nil
        check(element.ends["A"] == [expected], "launchEnds.A 的元素是\(name)：读出 \(element.ends["A"].map { "\($0)" } ?? "nil")")
        if expected == nil {
            check(problems.count == 1 && problems.first?.severity == .unknown && problems.first?.detail.contains("A 第 1 项不是非负整数时间戳") == true
                      && element.unreadableEnds == ["A"],
                  "launchEnds.A 的元素是\(name)：未验证（\(problems.map(\.detail))）")
        } else {
            check(problems.isEmpty && element.unreadableEnds.isEmpty, "launchEnds.A 的元素是 2^63 − 1（还在有符号 64 位里）：照常读出，没有问题")
        }
    }
    let null = roomBenchLaunches { $0.launchEnds["A"] = [NSNull()] }
    check(null.launches.ends["A"] == [nil] && null.launches.unreadableEnds == ["A"] && null.problems.count == 1 && null.problems.first?.severity == .unknown
              && null.problems.first?.detail.contains("A 第 1 项是 null") == true,
          "launchEnds.A 的元素是 null：这次进程的结束时刻没记下，未验证（\(null.problems.map(\.detail))）")

    // 没记下结束时刻的实例，后面再对目录也不重复报
    let twice = roomBenchReconciled { $0.launchEnds["A"] = [NSNull()] }
    check(twice.problems.count == 1 && twice.launches.unreadableEnds == ["A"], "元素是 null 的实例不再重复记「对不上」")

    // launchDirectories
    let directoryProblems: [(name: String, mutate: (inout RoomBenchCleanupSample) -> Void, fragment: String)] = [
        ("不是对象", { $0.root["launchDirectories"] = "x" as Any }, "launchDirectories 是「实例名 → 证据目录路径数组」"),
        ("某个实例不是数组", { $0.launchDirectories["A"] = 5 as Any }, "A：不是非空字符串组成的数组"),
        ("某个实例里有非字符串", { $0.launchDirectories["A"] = ["/evidence/A", 5] as Any }, "A：不是非空字符串组成的数组"),
        ("有不认识的实例", { $0.launchDirectories["D"] = ["/evidence/D"] as Any }, "D：不认识的实例"),
    ]
    for (name, mutate, fragment) in directoryProblems {
        let (damaged, problems) = roomBenchLaunches(mutate)
        check(roomBenchMentions(problems, severity: .damaged, fragment) && damaged.recordsEnds && damaged.unreadableEnds.isEmpty,
              "launchDirectories \(name)：记失败问题，launchEnds 照常读出（\(problems.map(\.detail))）")
    }
    let noDirectories = roomBenchReconciled { $0.root.removeValue(forKey: "launchDirectories") }
    check(noDirectories.launches.directories.isEmpty && noDirectories.problems.isEmpty && noDirectories.launches.recordsEnds, "没有 launchDirectories：目录交给调用方按命名规则找，结束时刻照常核对")

    // 只在更早的证据里用得上的两项
    let badBegan = roomBenchLaunches { $0.root["beganAt"] = "soon" }
    check(badBegan.launches.beganAt == nil && roomBenchMentions(badBegan.problems, severity: .damaged, "beganAt 是非负整数时间戳"), "beganAt 是字符串：记失败问题（\(badBegan.problems.map(\.detail))）")
    // 收尾结束时刻：控制包不可能晚于它，所以它也得读得对
    let badEnded = roomBenchLaunches { $0.root["endedAt"] = "later" }
    check(badEnded.launches.endedAt == nil && roomBenchMentions(badEnded.problems, severity: .damaged, "endedAt 是非负整数时间戳"), "endedAt 是字符串：记失败问题（\(badEnded.problems.map(\.detail))）")
    let earlyEnded = roomBenchLaunches { $0.root["endedAt"] = 121538424309290 }
    check(earlyEnded.launches.endedAt == 121538424309290 && roomBenchMentions(earlyEnded.problems, severity: .damaged, "收尾结束时刻不早于收尾开始时刻"),
          "endedAt 比 beganAt 早 1 纳秒：记失败问题（\(earlyEnded.problems.map(\.detail))）")
    let noBegan = roomBenchLaunches { $0.root.removeValue(forKey: "beganAt") }
    check(noBegan.launches.beganAt == nil && noBegan.problems.count == 1 && roomBenchMentions(noBegan.problems, severity: .damaged, "beganAt 是非负整数时间戳"),
          "没有 beganAt：记失败问题（\(noBegan.problems.map(\.detail))）")
    let noEnded = roomBenchLaunches { $0.root.removeValue(forKey: "endedAt") }
    check(noEnded.launches.endedAt == nil && noEnded.problems.count == 1 && roomBenchMentions(noEnded.problems, severity: .damaged, "endedAt 是非负整数时间戳"),
          "没有 endedAt：记失败问题（\(noEnded.problems.map(\.detail))）")
    let noExits = roomBenchLaunches { $0.root.removeValue(forKey: "exits") }
    check(noExits.launches.exitedInScenario.isEmpty && noExits.problems.count == 1 && roomBenchMentions(noExits.problems, severity: .damaged, "exits 是对象"),
          "没有 exits：记失败问题（\(noExits.problems.map(\.detail))）")
    let badExits = roomBenchLaunches { $0.root["exits"] = [1, 2] }
    check(badExits.launches.exitedInScenario.isEmpty && roomBenchMentions(badExits.problems, severity: .damaged, "exits 是对象"), "exits 是数组：记失败问题（\(badExits.problems.map(\.detail))）")
    let badExit = roomBenchLaunches { $0.exits["A#1"] = 5 }
    check(badExit.launches.exitedInScenario == ["H#1", "H#2"] && roomBenchMentions(badExit.problems, severity: .damaged, "exits 的每一项是对象"), "exits 的某一项不是对象：记失败问题，别的项照常（\(badExit.problems.map(\.detail))）")
    let legacy = roomBenchLaunches { $0.root.removeValue(forKey: "launchEnds") }
    check(legacy.launches.recordsEnds == false && legacy.problems.isEmpty && legacy.launches.beganAt == 121538424309291, "更早的证据没有 launchEnds：不算问题，调用方以收尾开始时刻代")
}

func roomBenchEvidenceRegistryTests() {
    let registry = """
    {"windows":[{"after":"start","instance":"B","item":"2P-1.8","label":"gate-loss-armed","what":"武装期门禁失效的 B 整局"},{"after":"firstDisable","instance":"A","item":"2P-1.8","label":"race-teleop","what":"Teleop 被拒的 A 自这一局的第一个失能包（过渡段）之后"}]}
    """
    let good = EvidenceFiles.zeroEnableWindows(text: registry)
    check(good.windows.count == 2 && good.problems.isEmpty && good.windows.first == EvidenceFiles.ZeroEnableRecord(label: "gate-loss-armed", item: "2P-1.8", what: "武装期门禁失效的 B 整局", instance: "B", after: "start")
              && good.windows.last?.after == "firstDisable",
          "zero-enable-windows.json：两条断言原样读出")
    check(EvidenceFiles.zeroEnableWindows(text: nil).windows.isEmpty && EvidenceFiles.zeroEnableWindows(text: nil).problems.isEmpty, "zero-enable-windows.json 不在：没有断言，也不算问题（调用方记未验证）")
    for (name, text) in [("被截断", "{\"windows\":[{\"after\""), ("不是对象", "[]"), ("windows 不是数组", "{\"windows\":\"none\"}")] {
        let damaged = EvidenceFiles.zeroEnableWindows(text: text)
        check(damaged.windows.isEmpty && damaged.problems.count == 1 && roomBenchMentions(damaged.problems, severity: .damaged, "是带 windows 数组的 JSON 对象"),
              "zero-enable-windows.json \(name)：记一条失败问题（\(damaged.problems.map(\.detail))）")
    }
    for (name, old, new, fragment) in [("起算点不认识", "\"after\":\"start\"", "\"after\":\"midnight\"", "after 字符串「midnight」"),
                                       ("起算点是布尔值", "\"after\":\"start\"", "\"after\":true", "after 布尔值"),
                                       ("实例不认识", "\"instance\":\"B\"", "\"instance\":\"X\"", "instance 字符串「X」"),
                                       ("没有实例", ",\"instance\":\"B\"", "", "instance 没有这一项"),
                                       ("没有局次", "\"label\":\"gate-loss-armed\",", "", "label 没有这一项")] {
        let damaged = EvidenceFiles.zeroEnableWindows(text: registry.replacingOccurrences(of: old, with: new))
        check(damaged.windows.count == 1 && damaged.windows.first?.label == "race-teleop" && damaged.problems.count == 1
                  && roomBenchMentions(damaged.problems, severity: .damaged, "windows 的每一条都读得出") && damaged.problems.first?.detail.contains(fragment) == true,
              "第一条断言\(name)：只拒这一条，记失败问题（\(damaged.problems.map(\.detail))）")
    }
    let notObject = EvidenceFiles.zeroEnableWindows(text: "{\"windows\":[5]}")
    check(notObject.windows.isEmpty && roomBenchMentions(notObject.problems, severity: .damaged, "不是 JSON 对象"), "某一条不是 JSON 对象：记失败问题")

    let moments = """
    {"moments":[{"firstDisabledPacket":121309097329125,"instance":"H","limitMilliseconds":200,"millisecondsAfterHandled":2.777,"name":"房主中止本局","packetsInWindow":322,"tEvent":121303859412541,"tIssued":121303857400000,"windowEnd":121315523017958},{"firstDisabledPacket":null,"instance":"A","limitMilliseconds":null,"name":"成员链路哑掉（相当于拔线，只能靠心跳超时发现）","tEvent":121475502445541,"tIssued":121475502445541,"windowEnd":121538574651333}]}
    """
    let read = EvidenceFiles.latencies(text: moments)
    let first = read.moments.first, last = read.moments.last
    check(read.moments.count == 2 && read.problems.isEmpty
              && first?.name == "房主中止本局" && first?.instance == "H" && first?.at == 121303859412541 && first?.issued == 121303857400000
              && first?.limitMilliseconds == 200 && first?.after == .handled
              && first?.claim.firstDisabledPacket == .value(121309097329125) && first?.claim.millisecondsAfterHandled == .value(2.777)
              && first?.claim.countFrom == .absent && first?.claim.windowEnd == .value(121315523017958)
              && last?.limitMilliseconds == nil && last?.issued == 121475502445541 && last?.after == .firstDisabled && last?.claim.firstDisabledPacket == .nothing,
          "latencies.json：两个关键时刻原样读出（记下的读数与 null 也一样）；没记合格上限的那段上限是 nil（只重算数值，不下判定）；没记 after 时命令类的从处理完那一刻数起，发出时刻与事件时刻相同的外部计时事件从首个失能包数起")
    check(EvidenceFiles.latencies(text: nil).moments.isEmpty && EvidenceFiles.latencies(text: nil).problems.isEmpty, "latencies.json 不在：没有关键时刻，也不算问题（调用方记未验证）")
    for (name, text) in [("被截断", "{\"moments\":[{\"instance\""), ("不是对象", "[1]"), ("moments 不是数组", "{\"moments\":\"none\"}")] {
        let damaged = EvidenceFiles.latencies(text: text)
        check(damaged.moments.isEmpty && damaged.problems.count == 1 && roomBenchMentions(damaged.problems, severity: .damaged, "是带 moments 数组的 JSON 对象"),
              "latencies.json \(name)：记一条失败问题（\(damaged.problems.map(\.detail))）")
    }
    // 第二条是完好的（带着发出时刻）：第一条坏了只拒第一条
    let other = ",{\"instance\":\"A\",\"limitMilliseconds\":null,\"name\":\"成员链路哑掉\",\"tEvent\":121475502445541,\"tIssued\":121475502445541}]}"
    func latencyText(_ entry: String) -> String { "{\"moments\":[" + entry + other }
    for (name, entry, fragment) in [
        ("不是 JSON 对象", "\"x\"", "不是 JSON 对象"),
        ("没有名称", "{\"instance\":\"H\",\"limitMilliseconds\":200,\"tEvent\":1,\"tIssued\":1}", "name 没有这一项"),
        ("实例不认识", "{\"instance\":\"X\",\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":1,\"tIssued\":1}", "instance 字符串「X」"),
        ("没有事件时刻", "{\"instance\":\"H\",\"limitMilliseconds\":200,\"name\":\"n\",\"tIssued\":1}", "tEvent 没有这一项"),
        ("事件时刻是字符串", "{\"instance\":\"H\",\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":\"soon\",\"tIssued\":1}", "tEvent 字符串「soon」"),
        ("事件时刻是布尔值", "{\"instance\":\"H\",\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":false,\"tIssued\":1}", "tEvent 布尔值"),
        ("合格上限是 1e300（修复前在这里 Int(…) 崩溃）", "{\"instance\":\"H\",\"limitMilliseconds\":1e300,\"name\":\"n\",\"tEvent\":1,\"tIssued\":1}", "limitMilliseconds 是不超过 3600000 的正数或 null"),
        ("合格上限是 0", "{\"instance\":\"H\",\"limitMilliseconds\":0,\"name\":\"n\",\"tEvent\":1,\"tIssued\":1}", "limitMilliseconds 是不超过 3600000 的正数或 null"),
        ("合格上限是负数", "{\"instance\":\"H\",\"limitMilliseconds\":-200,\"name\":\"n\",\"tEvent\":1,\"tIssued\":1}", "limitMilliseconds 是不超过 3600000 的正数或 null"),
        ("合格上限是字符串", "{\"instance\":\"H\",\"limitMilliseconds\":\"200\",\"name\":\"n\",\"tEvent\":1,\"tIssued\":1}", "limitMilliseconds 是不超过 3600000 的正数或 null"),
        ("合格上限是布尔值", "{\"instance\":\"H\",\"limitMilliseconds\":true,\"name\":\"n\",\"tEvent\":1,\"tIssued\":1}", "limitMilliseconds 是不超过 3600000 的正数或 null"),
    ] {
        let damaged = EvidenceFiles.latencies(text: latencyText(entry))
        check(damaged.moments.count == 1 && damaged.moments.first?.name == "成员链路哑掉" && damaged.problems.count == 1
                  && damaged.problems.first?.severity == .damaged && roomBenchMentions(damaged.problems, severity: .damaged, fragment),
              "第一个关键时刻\(name)：只拒这一条，记一条失败问题（\(damaged.problems.map(\.detail))）")
    }
    // 必需字段同时坏了几处：一条说明里逐个列出来，读得对的不列
    let several = EvidenceFiles.latencies(text: latencyText("{\"instance\":\"X\",\"limitMilliseconds\":200,\"tEvent\":\"soon\",\"tIssued\":1}"))
    check(several.moments.count == 1 && several.problems.count == 1 && several.problems.first?.detail.contains("instance 字符串「X」，tEvent 字符串「soon」") == true,
          "实例与事件时刻都不对：一条说明里只列这两个字段（\(several.problems.map(\.detail))）")
    check(EvidenceFiles.latencies(text: latencyText("{\"instance\":\"H\",\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":1}")).problems.first?.severity == .damaged,
          "没有发出时刻：记失败问题")
    let badIssued = EvidenceFiles.latencies(text: latencyText("{\"instance\":\"H\",\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":1,\"tIssued\":\"soon\"}"))
    check(badIssued.moments.count == 2 && badIssued.moments.first?.issued == nil && roomBenchMentions(badIssued.problems, severity: .damaged, "tIssued 是非负整数时间戳"),
          "发出时刻是字符串：这一段照常读出（只按事件处理完的时刻算），记失败问题（\(badIssued.problems.map(\.detail))）")
    // after：使能包从哪里数起。种类由发出时刻与事件时刻定；写了就要与它们对得上，不能替它改口径
    func latencyAfter(_ value: String, tIssued: String) -> (moments: [EvidenceFiles.LatencyRecord], problems: [EvidenceProblem]) {
        EvidenceFiles.latencies(text: "{\"moments\":[{\"instance\":\"H\",\"after\":\(value),\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":2,\"tIssued\":\(tIssued)}]}")
    }
    let consistentHandled = latencyAfter("\"handled\"", tIssued: "1")
    check(consistentHandled.moments.first?.after == .handled && consistentHandled.problems.isEmpty,
          "after 写了 handled，发出时刻早于事件时刻：对得上，从处理完那一刻数起")
    let consistentExternal = latencyAfter("\"firstDisabled\"", tIssued: "2")
    check(consistentExternal.moments.first?.after == .firstDisabled && consistentExternal.problems.isEmpty,
          "after 写了 firstDisabled，发出时刻等于事件时刻：对得上，从首个失能包数起")
    for (name, value, tIssued, rule, detail) in [
        ("命令类写成 firstDisabled，想把口径放宽", "\"firstDisabled\"", "1", "after 是 handled（发出时刻早于事件时刻）", "字符串「firstDisabled」"),
        ("外部计时写成 handled", "\"handled\"", "2", "after 是 firstDisabled（发出时刻等于事件时刻）", "字符串「handled」"),
        ("不认识的词", "\"soon\"", "1", "after 是 handled（发出时刻早于事件时刻）", "字符串「soon」"),
        ("数字", "5", "1", "after 是 handled（发出时刻早于事件时刻）", "数字 5"),
        ("布尔值", "true", "1", "after 是 handled（发出时刻早于事件时刻）", "布尔值 1"),
    ] {
        let damaged = EvidenceFiles.latencies(text: "{\"moments\":[{\"instance\":\"H\",\"after\":\(value),\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":2,\"tIssued\":\(tIssued)},"
            + "{\"instance\":\"A\",\"limitMilliseconds\":null,\"name\":\"成员链路哑掉\",\"tEvent\":121475502445541,\"tIssued\":121475502445541}]}")
        check(damaged.moments.count == 1 && damaged.moments.first?.name == "成员链路哑掉" && damaged.problems.count == 1
                  && damaged.problems.first?.rule == rule && damaged.problems.first?.detail.contains(detail) == true,
              "after \(name)：只拒这一条，记一条失败问题，说明里写明这一条该是什么（\(damaged.problems.map(\.rule))）")
    }
    let nullAfter = EvidenceFiles.latencies(text: latencyText("{\"instance\":\"H\",\"after\":null,\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":2,\"tIssued\":1}"))
    check(nullAfter.moments.first?.after == .handled && nullAfter.problems.isEmpty, "after 是 null：当作没记，命令类的从处理完那一刻数起")
    // 发出时刻是 null（没记）：拿两个时刻核对不了 after，口径定不下来（after = nil，#413）。不按命令类从严推断：
    // 外部计时的事件要到失能才知道出了事，那之前的使能包是正当的，推断成命令类会把它们数成违规
    let nullIssued = EvidenceFiles.latencies(text: latencyText("{\"instance\":\"H\",\"limitMilliseconds\":200,\"name\":\"n\",\"tEvent\":2,\"tIssued\":null}"))
    check(nullIssued.moments.count == 2 && nullIssued.moments.first?.after == nil && nullIssued.problems.isEmpty,
          "发出时刻是 null、没记 after：口径定不下来，不记问题，由判定记未验证（\(nullIssued.problems.map(\.detail))）")
    let nullIssuedRelaxed = latencyAfter("\"firstDisabled\"", tIssued: "null")
    check(nullIssuedRelaxed.moments.isEmpty && nullIssuedRelaxed.problems.count == 1
              && roomBenchMentions(nullIssuedRelaxed.problems, severity: .damaged, "发出时刻"),
          "发出时刻是 null、after 写 firstDisabled：没有发出时刻核对不了口径，判失败（\(nullIssuedRelaxed.problems.map(\.rule))）")

    // sync-deviation.json 的 perRound 与 summary.json
    let sync = EvidenceFiles.endings(text: "{\"perRound\":[{\"completesNaturally\":true,\"label\":\"clean-1\",\"tEnd\":121273623241750},{\"completesNaturally\":false,\"label\":\"abort\",\"tEnd\":121308852297000}]}")
    check(sync.usable && sync.problems.isEmpty && sync.endings == ["clean-1": EvidenceFiles.RoundEnding(endedAt: 121273623241750, completesNaturally: true),
                                                                    "abort": EvidenceFiles.RoundEnding(endedAt: 121308852297000, completesNaturally: false)],
          "sync-deviation.json：每局的结束时刻与是否自然跑完原样读出")
    check(!EvidenceFiles.endings(text: nil).usable && EvidenceFiles.endings(text: nil).problems.isEmpty, "sync-deviation.json 不在：读不出来，也不算问题（调用方记未验证）")
    for (name, text, fragment) in [("被截断", "{\"perRound\":[{\"label\"", "是带 perRound 数组的 JSON 对象"),
                                   ("perRound 不是数组", "{\"perRound\":\"none\"}", "是带 perRound 数组的 JSON 对象"),
                                   ("某一条不是对象", "{\"perRound\":[5]}", "不是 JSON 对象"),
                                   ("结束时刻是字符串", "{\"perRound\":[{\"label\":\"a\",\"tEnd\":\"later\",\"completesNaturally\":true}]}", "tEnd 字符串「later」"),
                                   ("结束时刻是负数", "{\"perRound\":[{\"label\":\"a\",\"tEnd\":-1,\"completesNaturally\":true}]}", "tEnd 数字 -1"),
                                   ("是否自然跑完是字符串", "{\"perRound\":[{\"label\":\"a\",\"tEnd\":1,\"completesNaturally\":\"yes\"}]}", "completesNaturally 字符串「yes」"),
                                   ("是否自然跑完是数字 1", "{\"perRound\":[{\"label\":\"a\",\"tEnd\":1,\"completesNaturally\":1}]}", "completesNaturally 数字 1"),
                                   ("是否自然跑完缺失", "{\"perRound\":[{\"label\":\"a\",\"tEnd\":1}]}", "completesNaturally 没有这一项")] {
        let damaged = EvidenceFiles.endings(text: text)
        check(damaged.endings.isEmpty && damaged.problems.count == 1 && roomBenchMentions(damaged.problems, severity: .damaged, fragment),
              "sync-deviation.json \(name)：记失败问题（\(damaged.problems.map(\.detail))）")
    }
    let twice = EvidenceFiles.endings(text: "{\"perRound\":[{\"label\":\"a\",\"tEnd\":1,\"completesNaturally\":true},{\"label\":\"a\",\"tEnd\":2,\"completesNaturally\":true}]}")
    check(twice.endings.count == 1 && twice.endings["a"]?.endedAt == 2 && roomBenchMentions(twice.problems, severity: .damaged, "重复"), "perRound 里标签重复：记失败问题")
    check(EvidenceFiles.baselineSHA(text: "{\"baselineSHA\":\"e7bd492\"}") == "e7bd492" && EvidenceFiles.baselineSHA(text: "{\"checks\":60}") == nil
              && EvidenceFiles.baselineSHA(text: nil) == nil && EvidenceFiles.baselineSHA(text: "{\"baselineSHA\":5}") == nil,
          "summary.json 的待验提交号：字符串读得出，缺失、不是字符串、文件不在都是 nil")
}

func roomBenchEvidenceArithmeticTests() {
    check(EvidenceArithmetic.difference(5, 2) == 3 && EvidenceArithmetic.difference(2, 5) == -3 && EvidenceArithmetic.difference(7, 7) == 0, "带饱和的相减：范围内的差与普通减法一样")
    // 2^63 以上的读数原本不该出现（时间戳读取时就不认）；这里直接拿它调相减，确认兜底的那一层不会算出错误的符号
    check(EvidenceArithmetic.difference(0, UInt64.max) == .min && EvidenceArithmetic.difference(UInt64.max, 0) == .max, "超出有符号 64 位：取边界值，不崩溃")
    let edge: UInt64 = UInt64(1) << 63
    check(EvidenceArithmetic.difference(edge - 1, 0) == .max && EvidenceArithmetic.difference(0, edge - 1) == -.max, "2^63 − 1 与 0 相减：正好落在边界上")
    check(EvidenceArithmetic.difference(edge, 0) == .max && EvidenceArithmetic.difference(0, edge) == .min, "2^63 与 0 相减：正方向放不下取上限，负方向正好是下限")
    check(EvidenceArithmetic.difference(edge + 5, 3) == .max && EvidenceArithmetic.difference(3, edge + 5) == .min && EvidenceArithmetic.difference(edge, edge) == 0,
          "2^63 以上的两个读数相减：按数值大小判符号，不按位重解释（得到 \(EvidenceArithmetic.difference(edge, 0))、\(EvidenceArithmetic.difference(0, edge))）")
    // 坏证据里的离谱时刻：只算出离谱的数，不让同步统计崩溃
    check(SyncStatistics.spreadMilliseconds([0, UInt64.max]) == Double(Int64.max) / 1_000_000, "极差：时刻离谱时算出有符号 64 位上限的毫秒数")
    check(SyncStatistics.differenceMilliseconds(0, UInt64.max) == Double(edge) / 1_000_000, "两两差值：同上（取绝对值，下限的绝对值是 2^63）")
    check(SyncStatistics.latenessMilliseconds(packetAt: UInt64.max, startAt: 0, edge: .start, auto: 999, transition: 999, teleop: 999) == Double(Int64.max) / 1_000_000
              && SyncStatistics.latenessMilliseconds(packetAt: 0, startAt: UInt64.max, edge: .start, auto: 999, transition: 999, teleop: 999) == Double(Int64.min) / 1_000_000,
          "迟到量（起点的标称偏移是 0）：时刻离谱时取边界值，不崩溃")

    // 控制包记录里的离谱时刻按「没有可用的时刻」处理，不当成窗口外的包放过
    let directory = roomBenchScratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let absurd = directory.appendingPathComponent("absurd.jsonl")
    try? (roomBenchControlLine(roomBenchStart, enabled: false, mode: 0) + "\n"
          + "{\"bytes\":1024,\"dir\":\"controlOut\",\"enabled\":true,\"estop\":false,\"hex\":\"\",\"mode\":0,\"seq\":1,\"t\":9223372036854775808}\n"
          + "{\"bytes\":1024,\"dir\":\"controlOut\",\"enabled\":true,\"estop\":false,\"hex\":\"\",\"mode\":0,\"seq\":2,\"t\":123456789012345678901234567890}\n")
        .write(toFile: absurd.path, atomically: true, encoding: .utf8)
    let read = ControlRecord.read(files: [absurd.path], from: 0, to: UInt64.max)
    check(read.packets.count == 1 && read.missingTimestamp == 2 && read.unreadable.isEmpty && read.unparseableLines == 0,
          "两个使能包的时刻在 2^63 及以上：都按「没有可用的时刻」记下（得到 \(read.missingTimestamp) 个），不进控制包列表")
    let verdict = NoEnableCheck.verdict(read, from: roomBenchStart, to: roomBenchStart + roomBenchSecond)
    check(!verdict.passed && verdict.enabledPackets == 0 && verdict.problems.contains { $0.contains("缺时间戳或时间戳无效") },
          "这样的记录交给零使能判定：数到的使能包是 0 个，仍然不通过（\(verdict.problems)）")
    check(read.reversedTimestamps == 0, "时刻超出范围的包不参与先后的比较：剩下的包按序，整份记录没有逆序")

    // 时刻还在范围内、只是离谱地远的使能包：落在所有窗口之外，窗口里的读数是干净的。
    // 整份记录的先后里看得出倒退，照样不通过
    let farFuture = directory.appendingPathComponent("far-future.jsonl")
    let far = roomBenchStart + 9_000_000_000_000_000_000
    try? ([roomBenchControlLine(roomBenchStart, enabled: false, mode: 0), roomBenchControlLine(far, enabled: true, mode: 0),
           roomBenchControlLine(roomBenchStart + roomBenchSecond / 50, enabled: false, mode: 0),
           roomBenchControlLine(roomBenchStart + roomBenchSecond, enabled: false, mode: 0)].joined(separator: "\n") + "\n")
        .write(toFile: farFuture.path, atomically: true, encoding: .utf8)
    let hidden = ControlRecord.read(files: [farFuture.path], from: roomBenchStart, to: roomBenchStart + roomBenchSecond)
    check(hidden.packets.count == 3 && hidden.packets.allSatisfy { !$0.enabled } && hidden.reversedTimestamps == 1 && hidden.outOfOrder == 0 && hidden.missingTimestamp == 0,
          "时刻挪到 9000 秒之后的使能包：窗口里只剩 3 个失能包，窗口内没有逆序，整份记录有 1 处逆序（得到 \(hidden.reversedTimestamps) 处）")
    check(hidden.narrowed(from: roomBenchStart, to: roomBenchStart + roomBenchSecond / 2).reversedTimestamps == 1, "收窄窗口也不丢整份记录的逆序")
    // 排在文件最末尾的离谱时刻：后面没有包可以比先后，靠整份记录的最后一个时刻对上收尾结束时刻来发现
    let trailing = directory.appendingPathComponent("trailing.jsonl")
    try? ([roomBenchControlLine(roomBenchStart, enabled: false, mode: 0), roomBenchControlLine(roomBenchStart + roomBenchSecond, enabled: false, mode: 0),
           roomBenchControlLine(far, enabled: true, mode: 0)].joined(separator: "\n") + "\n").write(toFile: trailing.path, atomically: true, encoding: .utf8)
    check(ControlRecord.lastPacket(at: [trailing.path]) == far, "整份记录最后一个控制包的时刻读得出（不限窗口）：\(ControlRecord.lastPacket(at: [trailing.path]).map { "\($0)" } ?? "nil")")
    check(ControlRecord.lastPacket(at: [trailing.path, farFuture.path]) == far && ControlRecord.lastPacket(at: [directory.appendingPathComponent("none.jsonl").path]) == nil,
          "多份文件取最晚的；文件不在是 nil")
    let hiddenVerdict = NoEnableCheck.verdict(hidden, from: roomBenchStart, to: roomBenchStart + roomBenchSecond)
    check(!hiddenVerdict.passed && hiddenVerdict.enabledPackets == 0 && hiddenVerdict.problems.contains { $0.contains("时间逆序（不限窗口）") },
          "这样的记录交给零使能判定：窗口里数到的使能包是 0 个，仍然不通过（\(hiddenVerdict.problems)）")
}

// MARK: 倒数段的零使能窗口（#394）
// 武装之后到统一开赛之前约 5 秒的倒数，原先没有任何窗口盖住：实跑只在观察到武装那一刻查一次「没有任何一台使能」，
// 离线重算没有这一段的断言。时刻取自 2026-12-21 那轮 5A 的量级：观察到武装比开赛命令晚 0.5–3.5 ms，
// 统一开赛在命令之后 5.0 秒，最早的正当使能包在统一开赛之后 7.35 ms。

private let roomBenchCommand: UInt64 = roomBenchStart
private let roomBenchArmed: UInt64 = roomBenchStart + 2_417_000
private let roomBenchUnified: UInt64 = roomBenchStart + 5_002_467_000
private let roomBenchFirstLegitEnable: UInt64 = roomBenchStart + 5_009_820_000

/// 倒数段前后的控制包：开赛命令前 200 ms 到统一开赛后 200 ms，每 20 ms 一个；统一开赛之后 7.35 ms 起是 Auto 使能包。
/// 再补上落在几个关键时刻上的包：开赛命令、观察到武装、统一开赛前最后一拍、统一开赛那一刻。
private func roomBenchCountdownPackets() -> [(at: UInt64, enabled: Bool, mode: Int)] {
    var packets: [(at: UInt64, enabled: Bool, mode: Int)] = []
    var at = roomBenchCommand - 200 * roomBenchMillisecond
    while at <= roomBenchUnified + 200 * roomBenchMillisecond {
        packets.append((at, at >= roomBenchFirstLegitEnable, at >= roomBenchFirstLegitEnable ? 2 : 0))
        at += roomBenchZeroTick
    }
    for moment in [roomBenchCommand, roomBenchArmed, roomBenchUnified - roomBenchZeroTick, roomBenchUnified] { packets.append((moment, false, 0)) }
    return packets.sorted { $0.at < $1.at }
}

private func roomBenchCountdownLines(_ packets: [(at: UInt64, enabled: Bool, mode: Int)]) -> [String] {
    packets.map { roomBenchControlLine($0.at, enabled: $0.enabled, mode: $0.mode) }
}

/// 把失能包改成使能包：时刻 `at` 上原有的包就改它，没有就加一个。哪种模式都算使能包。
private func roomBenchCountdownForging(_ moments: [UInt64], mode: Int = 0) -> [(at: UInt64, enabled: Bool, mode: Int)] {
    var packets = roomBenchCountdownPackets()
    for at in moments {
        if let index = packets.firstIndex(where: { $0.at == at }) {
            packets[index].enabled = true
            packets[index].mode = mode
        } else {
            packets.append((at, true, mode))
        }
    }
    return packets.sorted { $0.at < $1.at }
}

/// 与驱动里「倒数段零使能包」同样的步骤：定窗口的两端，读窗口里的记录，再判。
private func roomBenchCountdownVerdict(_ lines: [String]) -> NoEnableCheck.Verdict? {
    guard let bounds = CountdownWindow.bounds(command: roomBenchCommand, armed: roomBenchArmed, startAt: roomBenchUnified) else { return nil }
    return NoEnableCheck.verdict(roomBenchZeroRead(lines).narrowed(from: bounds.from, to: bounds.to), from: bounds.from, to: bounds.to)
}

private func roomBenchCountdownVerdict(_ packets: [(at: UInt64, enabled: Bool, mode: Int)]) -> NoEnableCheck.Verdict? {
    roomBenchCountdownVerdict(roomBenchCountdownLines(packets))
}

func roomBenchCountdownWindowTests() {
    func mentions(_ verdict: NoEnableCheck.Verdict?, _ fragment: String) -> Bool { verdict?.problems.contains { $0.contains(fragment) } == true }
    // 窗口的两端：开赛命令到统一开赛时刻（两端都算在内）。武装时刻、统一开赛时刻缺哪个都定不下来，交给调用方记未验证
    let bounds = CountdownWindow.bounds(command: roomBenchCommand, armed: roomBenchArmed, startAt: roomBenchUnified)
    check(bounds?.from == roomBenchCommand && bounds?.to == roomBenchUnified, "倒数段窗口从开赛命令到统一开赛时刻（得到 \(bounds.map { "\($0.from)–\($0.to)" } ?? "nil")）")
    check(CountdownWindow.bounds(command: roomBenchCommand, armed: nil, startAt: roomBenchUnified) == nil, "没记这个实例的武装时刻（tArmed）：窗口定不下来")
    check(CountdownWindow.bounds(command: roomBenchCommand, armed: roomBenchArmed, startAt: nil) == nil, "没记这一局的统一开赛时刻（tStartAt）：窗口定不下来")
    check(CountdownWindow.bounds(command: roomBenchCommand, armed: roomBenchCommand, startAt: roomBenchUnified) == nil
              && CountdownWindow.bounds(command: roomBenchCommand, armed: roomBenchArmed, startAt: roomBenchArmed) == nil,
          "武装时刻不晚于开赛命令、或不早于统一开赛时刻：这样的记录定不出窗口")
    let tight = CountdownWindow.bounds(command: roomBenchCommand, armed: roomBenchCommand + 1, startAt: roomBenchArmed + 1)
    check(tight?.from == roomBenchCommand && tight?.to == roomBenchArmed + 1,
          "武装时刻紧挨着开赛命令之后、统一开赛紧挨着武装之后：窗口照样定得出来，两端不随武装时刻变")
    let packets = roomBenchCountdownPackets()
    let inWindow = packets.filter { $0.at >= roomBenchCommand && $0.at <= roomBenchUnified }

    // 没做手脚：倒数段全是失能包，通过；统一开赛之后的正当使能包一个都不在窗口里
    let clean = roomBenchCountdownVerdict(packets)
    check(clean?.passed == true && clean?.enabledPackets == 0 && clean?.problems.isEmpty == true, "倒数段全是失能包：通过（\(clean?.problems ?? ["定不出窗口"])）")
    check(clean?.packets == inWindow.count, "窗口里的控制包正好是开赛命令到统一开赛时刻之间的那些：\(inWindow.count) 个（得到 \(clean?.packets ?? -1)）")
    // 开赛命令之前大厅里手动使能过：不在窗口里
    var lobby = packets
    for index in lobby.indices where lobby[index].at >= roomBenchCommand - 100 * roomBenchMillisecond && lobby[index].at < roomBenchCommand - 40 * roomBenchMillisecond {
        lobby[index].enabled = true
    }
    check(lobby.contains { $0.enabled && $0.at < roomBenchCommand } && roomBenchCountdownVerdict(lobby)?.passed == true,
          "开赛命令之前（大厅里）的使能包不算在倒数段里")

    // 武装后一瞬间、倒数中段、开赛边界：每个位置、每种模式都数到。窗口从开赛命令起，命令到观察到武装之间那一两毫秒也在里面
    let middle = (roomBenchArmed + roomBenchUnified) / 2
    let spots: [(String, UInt64)] = [
        ("开赛命令那一刻", roomBenchCommand),
        ("开赛命令之后 1 ms（还没观察到武装）", roomBenchCommand + roomBenchMillisecond),
        ("观察到武装之前 1 纳秒", roomBenchArmed - 1),
        ("观察到武装那一刻", roomBenchArmed),
        ("武装之后 1 ms", roomBenchArmed + roomBenchMillisecond),
        ("倒数中段", middle),
        ("统一开赛前最后一拍", roomBenchUnified - roomBenchZeroTick),
        ("统一开赛那一刻（终点本身）", roomBenchUnified),
    ]
    for (name, at) in spots {
        for mode in [0, 1, 2] {
            let verdict = roomBenchCountdownVerdict(roomBenchCountdownForging([at], mode: mode))
            check(verdict?.passed == false && verdict?.enabledPackets == 1 && verdict?.firstEnabledPacket == at && verdict?.problems == ["出现了 1 个使能包"],
                  "使能包落在\(name)（模式 \(mode)）：在倒数段窗口里，不通过（数到 \(verdict?.enabledPackets ?? -1) 个：\(verdict?.problems ?? ["定不出窗口"])）")
        }
    }
    // 接连冒出三个：数到 3 个，首个是第一个
    let burst = roomBenchCountdownVerdict(roomBenchCountdownForging((0..<3).map { middle + UInt64($0) * roomBenchZeroTick }))
    check(burst?.passed == false && burst?.enabledPackets == 3 && burst?.firstEnabledPacket == middle, "倒数中段接连冒出三个使能包：数到 3 个（得到 \(burst?.enabledPackets ?? -1) 个）")

    // 开赛之后的使能是正当的：窗口到统一开赛时刻为止，之后的不数
    let justAfter = roomBenchCountdownVerdict(roomBenchCountdownForging([roomBenchUnified + 1]))
    check(justAfter?.passed == true && justAfter?.enabledPackets == 0 && justAfter?.problems.isEmpty == true, "统一开赛之后 1 纳秒的使能包不在窗口里：倒数段照常通过")
    let afterBurst = roomBenchCountdownVerdict(roomBenchCountdownForging([roomBenchUnified + roomBenchZeroTick, roomBenchFirstLegitEnable, roomBenchUnified + 100 * roomBenchMillisecond]))
    check(afterBurst?.passed == true && afterBurst?.enabledPackets == 0, "统一开赛之后的三个使能包（正当的起跑包在内）都不数（得到 \(afterBurst?.enabledPackets ?? -1) 个）")

    // 证据站不住：坏行、缺时间戳、判读不了、时间逆序，落在倒数段里也好、落在开赛命令之前也好，都不通过
    let lines = roomBenchCountdownLines(packets)
    let middleIndex = lines.firstIndex { Int64(roomBenchControlTime($0)) >= Int64(middle) }!
    check(middleIndex > 10 && middleIndex < lines.count - 10, "倒数正中那一行在记录的中段（第 \(middleIndex + 1) 行）")
    var torn = lines
    torn[middleIndex] = "{\"alliance\":0,\"bytes\":1024,\"dir\":\"controlOut\",\"enab"
    let corrupt = roomBenchCountdownVerdict(torn)
    check(corrupt?.passed == false && corrupt?.enabledPackets == 0 && mentions(corrupt, "不是合法 JSON"), "倒数段里有一行被截断：不通过（\(corrupt?.problems ?? ["定不出窗口"])）")
    var tornBefore = lines
    tornBefore[3] = "{\"alliance\":0,\"bytes\":1024,\"dir\":\"controlOut\",\"enab"
    let corruptBefore = roomBenchCountdownVerdict(tornBefore)
    check(corruptBefore?.passed == false && mentions(corruptBefore, "不是合法 JSON"), "坏行在开赛命令之前：整份记录都不可信，照样不通过")
    var unstamped = lines
    unstamped[middleIndex] = "{\"bytes\":1024,\"dir\":\"controlOut\",\"enabled\":false,\"estop\":false,\"hex\":\"\",\"mode\":0,\"seq\":5}"
    let unstampedVerdict = roomBenchCountdownVerdict(unstamped)
    check(unstampedVerdict?.passed == false && unstampedVerdict?.enabledPackets == 0 && mentions(unstampedVerdict, "缺时间戳"), "倒数段里有一个控制包缺时间戳：不通过（\(unstampedVerdict?.problems ?? ["定不出窗口"])）")
    var hidden = unstamped
    hidden[middleIndex] = "{\"bytes\":1024,\"dir\":\"controlOut\",\"enabled\":true,\"estop\":false,\"hex\":\"\",\"mode\":0,\"seq\":5}"
    let hiddenVerdict = roomBenchCountdownVerdict(hidden)
    check(hiddenVerdict?.passed == false && mentions(hiddenVerdict, "缺时间戳"), "一个使能包丢了时间戳：不能当它不存在，不通过")
    var blind = lines
    blind[middleIndex] = roomBenchZeroUnreadableLine(middle)
    let blindVerdict = roomBenchCountdownVerdict(blind)
    check(blindVerdict?.passed == false && blindVerdict?.enabledPackets == 0 && mentions(blindVerdict, "判读不了"), "倒数段里有一个包判读不了：不通过（\(blindVerdict?.problems ?? ["定不出窗口"])）")
    var shuffled = lines
    shuffled.swapAt(middleIndex, middleIndex + 1)
    let shuffledVerdict = roomBenchCountdownVerdict(shuffled)
    check(shuffledVerdict?.passed == false && mentions(shuffledVerdict, "时间逆序"), "倒数段里两个相邻的控制包时间逆序：不通过")

    // 证据盖不住整个窗口：倒数中段断了、开头没包、结尾没包，数出来的 0 个都不算数
    let gap = lines.filter { Int64(roomBenchControlTime($0)) < Int64(middle) - 600_000_000 || Int64(roomBenchControlTime($0)) > Int64(middle) + 600_000_000 }
    let gapVerdict = roomBenchCountdownVerdict(gap)
    check(gapVerdict?.passed == false && gapVerdict?.enabledPackets == 0 && mentions(gapVerdict, "这一段没有控制包"), "倒数中段少了 1.2 秒的包：这一段没被观测到，不通过（\(gapVerdict?.problems ?? ["定不出窗口"])）")
    let lateStart = lines.filter { Int64(roomBenchControlTime($0)) >= Int64(roomBenchCommand) + 1_100_000_000 }
    let lateVerdict = roomBenchCountdownVerdict(lateStart)
    check(lateVerdict?.passed == false && mentions(lateVerdict, "才有第一个控制包"), "开赛命令之后 1.1 秒才有第一个包：开头这一段没被观测到，不通过")
    let earlyEnd = lines.filter { Int64(roomBenchControlTime($0)) < Int64(roomBenchUnified) - 1_100_000_000 }
    let earlyVerdict = roomBenchCountdownVerdict(earlyEnd)
    check(earlyVerdict?.passed == false && earlyVerdict?.enabledPackets == 0 && mentions(earlyVerdict, "记录断了"), "记录在统一开赛前 1.1 秒就断了：不通过（\(earlyVerdict?.problems ?? ["定不出窗口"])）")
    let nowhere = roomBenchCountdownVerdict(lines.filter { Int64(roomBenchControlTime($0)) < Int64(roomBenchCommand) })
    check(nowhere?.passed == false && nowhere?.packets == 0 && mentions(nowhere, "没有能判读的控制包"), "开赛命令之后一个包都没有：不通过")
    // 断在容差之内（1 秒）照常判
    let nearly = lines.filter { Int64(roomBenchControlTime($0)) < Int64(roomBenchUnified) - 900_000_000 }
    check(roomBenchCountdownVerdict(nearly)?.passed == true, "记录比统一开赛早断 900 ms：还在容差之内，照常通过")
}

/// 一行控制包记录里的时刻。
private func roomBenchControlTime(_ line: String) -> UInt64 {
    guard let open = line.range(of: "\"t\":") else { fatalError("测试记录里没有时刻：\(line)") }
    let rest = line[open.upperBound...]
    return UInt64(rest.prefix { $0.isNumber })!
}

// MARK: 登记清单齐不齐（#407）
// zero-enable-windows.json 是一份登记清单。整条删掉之后，剩下的逐条判都会通过，所以不能只看剩下的那些：
// 要拿它对照 summary.json 记的登记数（总数、按起算点分类的计数）、按局次记录该有的倒数段断言、联测计划里场景登记的断言。
// 样本取自 2026-12-22 那轮 5A：17 局，场景登记 8 条，倒数段 49 段。

private let roomBenchPlanRounds: [(label: String, participants: [String])] = [
    ("readonly-armed", ["H", "A", "B"]), ("clean-1", ["H", "A", "B"]), ("clean-2", ["H", "A", "B"]), ("clean-3", ["H", "A", "B"]),
    ("abort", ["H", "A", "B"]), ("local-stop", ["H", "A", "B"]), ("local-estop", ["H", "A", "B"]), ("astop", ["H", "A", "B"]),
    ("kick", ["H", "A", "B"]), ("gate-loss-armed", ["H", "A", "B"]), ("race-start", ["H", "A", "B"]), ("race-teleop", ["H", "A", "B"]),
    ("gate-loss-auto", ["H", "A", "B"]), ("link-cut", ["H", "A", "B"]), ("link-blackhole", ["H", "A", "B"]),
    ("host-crash", ["H", "B"]), ("host-quit", ["H", "B"]),
]
private let roomBenchPlan: [(label: String, instance: String, after: String)] = [
    ("gate-loss-armed", "B", "start"), ("race-start", "B", "start"), ("race-teleop", "A", "firstDisable"), ("gate-loss-auto", "A", "firstDisable"),
    ("link-cut", "A", "firstDisable"), ("link-blackhole", "A", "firstDisable"), ("host-crash", "A", "start"), ("host-quit", "A", "start"),
]

private func roomBenchScenarioRecords() -> [EvidenceFiles.ZeroEnableRecord] {
    roomBenchPlan.map { EvidenceFiles.ZeroEnableRecord(label: $0.label, item: "2P", what: "场景登记的断言", instance: $0.instance, after: $0.after) }
}

private func roomBenchCountdownRecords(rounds: [(label: String, participants: [String])] = roomBenchPlanRounds) -> [EvidenceFiles.ZeroEnableRecord] {
    rounds.flatMap { round in round.participants.map { EvidenceFiles.ZeroEnableRecord(label: round.label, item: "2P-1.9", what: "倒数段", instance: $0, after: "armed") } }
}

private func roomBenchExpectations(count: UInt64? = 57, kinds: [String: UInt64]? = ["start": 4, "firstDisable": 4, "armed": 49],
                                   rounds: [(label: String, participants: [String])] = roomBenchPlanRounds) -> EvidenceFiles.RegistryExpectations {
    var expectations = EvidenceFiles.RegistryExpectations()
    expectations.summaryCount = count
    expectations.summaryKinds = kinds
    expectations.countdown = rounds.flatMap { round in round.participants.map { EvidenceFiles.RegistryExpectations.Pair(label: round.label, instance: $0) } }
    expectations.roundLabels = Set(rounds.map(\.label))
    expectations.planned = roomBenchPlan.map { EvidenceFiles.RegistryExpectations.Planned(label: $0.label, instance: $0.instance, after: $0.after) }
    return expectations
}

private func roomBenchAudit(_ windows: [EvidenceFiles.ZeroEnableRecord], entries: Int? = nil, _ expectations: EvidenceFiles.RegistryExpectations) -> [EvidenceProblem] {
    EvidenceFiles.auditZeroEnableRegistry(windows, entries: entries ?? windows.count, expectations: expectations)
}

private func roomBenchRules(_ problems: [EvidenceProblem]) -> [String] { problems.map(\.rule) }

private func roomBenchRegistryText(_ windows: [EvidenceFiles.ZeroEnableRecord]) -> String {
    let entries: [[String: Any]] = windows.map { ["label": $0.label, "item": $0.item, "what": $0.what, "instance": $0.instance, "after": $0.after] }
    return String(data: try! JSONSerialization.data(withJSONObject: ["windows": entries]), encoding: .utf8)!
}

func roomBenchRegistryAuditTests() {
    let complete = roomBenchScenarioRecords() + roomBenchCountdownRecords()
    let legacy = roomBenchScenarioRecords()
    check(complete.count == 57 && roomBenchCountdownRecords().count == 49, "样本：场景登记 8 条、倒数段 49 段，共 57 条（得到 \(complete.count) / \(roomBenchCountdownRecords().count)）")
    check(roomBenchAudit(complete, roomBenchExpectations()).isEmpty, "登记清单齐全、与摘要对得上：没有问题")
    check(roomBenchAudit(legacy, roomBenchExpectations(count: 8, kinds: nil)).isEmpty, "更早的登记清单（只有场景登记的 8 条，摘要只有总数）：不算问题")
    check(roomBenchAudit(legacy, roomBenchExpectations(count: 8, kinds: ["start": 4, "firstDisable": 4])).isEmpty,
          "摘要按起算点分类的计数里没有倒数段、清单里也没有：对得上")
    func without(_ label: String, _ instance: String, _ after: String, from records: [EvidenceFiles.ZeroEnableRecord] = complete) -> [EvidenceFiles.ZeroEnableRecord] {
        records.filter { !($0.label == label && $0.instance == instance && $0.after == after) }
    }
    func mentions(_ problems: [EvidenceProblem], _ text: String) -> Bool { problems.contains { $0.detail.contains(text) } }
    let fullKinds: [String: UInt64] = ["start": 4, "firstDisable": 4, "armed": 49]

    // #407 的原例：Teleop 被拒的 A 那一条整条删掉。摘要没动：条数对不上，联测计划里也少了它
    let omitted = roomBenchAudit(without("race-teleop", "A", "firstDisable"), roomBenchExpectations())
    check(Set(roomBenchRules(omitted)) == ["条数与 summary.json 记的登记数对得上", "各起算点的条数与 summary.json 记的对得上", "联测计划里场景登记的断言都在"]
              && omitted.allSatisfy({ $0.severity == .damaged && $0.file == "zero-enable-windows.json" })
              && omitted.contains { $0.detail.contains("56") && $0.detail.contains("57") } && mentions(omitted, "race-teleop"),
          "删掉 Teleop 被拒的 A 那一条、摘要没动：条数对不上，联测计划里也少了它（\(omitted.map(\.rule))）")
    // 摘要的总数跟着改小，更早的摘要没有分类计数：剩下的每一条都对得上，只有联测计划看得出少了一条
    let consistent = roomBenchAudit(without("race-teleop", "A", "firstDisable"), roomBenchExpectations(count: 56, kinds: nil))
    check(roomBenchRules(consistent) == ["联测计划里场景登记的断言都在"] && mentions(consistent, "race-teleop") && mentions(consistent, "A"),
          "总数也改成 56：条数对得上，联测计划里少了 Teleop 被拒的 A（\(consistent.map(\.detail))）")
    let fullyConsistent = roomBenchAudit(without("race-teleop", "A", "firstDisable"), roomBenchExpectations(count: 56, kinds: ["start": 4, "firstDisable": 3, "armed": 49]))
    check(roomBenchRules(fullyConsistent) == ["联测计划里场景登记的断言都在"], "总数和分类计数都跟着改：还是只有联测计划看得出少了一条")
    // 分类计数对不上
    let kindsOff = roomBenchAudit(complete, roomBenchExpectations(kinds: ["start": 4, "firstDisable": 4, "armed": 48]))
    check(roomBenchRules(kindsOff) == ["各起算点的条数与 summary.json 记的对得上"] && mentions(kindsOff, "armed"),
          "清单里倒数段 49 条、摘要记的是 48：记失败问题，写明是哪一个起算点（\(kindsOff.map(\.detail))）")
    // 倒数段少登记一段
    let shortCountdown = roomBenchAudit(without("clean-3", "B", "armed"), roomBenchExpectations(count: 56, kinds: ["start": 4, "firstDisable": 4, "armed": 48]))
    check(roomBenchRules(shortCountdown) == ["每局每个参赛实例都登记了倒数段断言"] && mentions(shortCountdown, "clean-3") && mentions(shortCountdown, "B"),
          "倒数段少登记了 clean-3 的 B，摘要也跟着改：按局次记录对得出来（\(shortCountdown.map(\.detail))）")
    // 倒数段登记到了没参赛的实例上
    let outsider = complete + [EvidenceFiles.ZeroEnableRecord(label: "clean-1", item: "2P-1.9", what: "倒数段", instance: "C", after: "armed")]
    let stray = roomBenchAudit(outsider, roomBenchExpectations(count: 58, kinds: ["start": 4, "firstDisable": 4, "armed": 50]))
    check(roomBenchRules(stray) == ["登记的倒数段断言都对得上一局的参赛实例"] && mentions(stray, "C"),
          "给没参赛的 C 登记了 clean-1 的倒数段：记失败问题（\(stray.map(\.detail))）")
    // 重复登记
    let twice = roomBenchAudit(complete + [roomBenchScenarioRecords()[0]], roomBenchExpectations(count: 58, kinds: ["start": 5, "firstDisable": 4, "armed": 49]))
    check(roomBenchRules(twice) == ["同一条断言不重复登记"] && mentions(twice, "gate-loss-armed"),
          "同一条断言登记了两次，摘要也多记一条：记失败问题（\(twice.map(\.detail))）")
    // 错配：改成别的局、别的实例、别的起算点。联测计划里少了原来那条，多出一条对不上的
    for (name, label, instance, after, kinds) in [("别的局", "race-start", "A", "firstDisable", fullKinds),
                                                   ("别的实例", "race-teleop", "B", "firstDisable", fullKinds),
                                                   ("别的起算点", "race-teleop", "A", "start", ["start": 5, "firstDisable": 3, "armed": 49] as [String: UInt64])] {
        var mismatched = complete
        let index = mismatched.firstIndex { $0.label == "race-teleop" && $0.instance == "A" }!
        mismatched[index].label = label
        mismatched[index].instance = instance
        mismatched[index].after = after
        let problems = roomBenchAudit(mismatched, roomBenchExpectations(kinds: kinds))
        check(Set(roomBenchRules(problems)) == ["联测计划里场景登记的断言都在", "登记的场景断言都在联测计划里"]
                  && mentions(problems, label) && mentions(problems, instance),
              "Teleop 被拒的 A 那一条改成\(name)：联测计划里少了原来那条，多出一条对不上的（\(problems.map(\.rule))）")
    }
    var unknown = complete
    let unknownIndex = unknown.firstIndex { $0.label == "race-teleop" && $0.instance == "A" }!
    unknown[unknownIndex].label = "no-such-round"
    check(roomBenchRules(roomBenchAudit(unknown, roomBenchExpectations())) == ["联测计划里场景登记的断言都在", "登记的场景断言都在联测计划里"],
          "标签改成了没有这一局的：同上，两边都对不上")
    // 计划里的某一局这一轮没跑到：不算缺
    // （房主正常退出那一局两个参赛实例：少 1 条场景登记与 2 段倒数，共 54 条）
    let earlyStop = roomBenchAudit(complete.filter { $0.label != "host-quit" }, roomBenchExpectations(count: 54, kinds: ["start": 3, "firstDisable": 4, "armed": 47], rounds: roomBenchPlanRounds.filter { $0.label != "host-quit" }))
    check(earlyStop.isEmpty, "这一轮在房主正常退出那一局之前就停了：计划里它的断言与倒数段都不算缺")
    // 倒数段全删、摘要也改回更早驱动的样子：与更早的登记文件分不开，不算问题（倒数段照样按局次记录判）
    check(roomBenchAudit(legacy, roomBenchExpectations(count: 8, kinds: nil)).isEmpty, "倒数段一条都没登记、摘要只有场景登记的 8 条：与更早的驱动分不开，不算问题")
    // 摘要的总数读不出来、或者没有：条数没法对，其余照查
    // 摘要的总数读不出来、或者没有：条数没法对，其余照查（清单在而摘要里没有这一项，由离线重算那头判，见 summaryRegistry 的用例）
    check(roomBenchRules(roomBenchAudit(without("race-teleop", "A", "firstDisable"), roomBenchExpectations(count: nil, kinds: nil))) == ["联测计划里场景登记的断言都在"],
          "摘要的总数读不出来、或者没有：条数不比，联测计划照对")
    let nothing = roomBenchRules(roomBenchAudit([], entries: 0, roomBenchExpectations()))
    check(Set(nothing) == ["条数与 summary.json 记的登记数对得上", "各起算点的条数与 summary.json 记的对得上", "每局每个参赛实例都登记了倒数段断言", "联测计划里场景登记的断言都在"],
          "清单一条都没有、摘要说有 57 条：条数对不上，49 段倒数段与计划里的 8 条全缺（\(nothing)）")

    // 登记文件本身：条数按文件里的算，读不出来的那些也占一条
    let parsed = EvidenceFiles.zeroEnableWindows(text: roomBenchRegistryText(complete))
    check(parsed.windows.count == 57 && parsed.entries == 57 && parsed.problems.isEmpty && parsed.windows.last?.after == "armed" && parsed.windows.last?.instance == "B",
          "带倒数段登记的 zero-enable-windows.json：57 条原样读出，after = armed 认得")
    let mixed = EvidenceFiles.zeroEnableWindows(text: String(roomBenchRegistryText(complete).dropLast(2)) + ",5]}")
    check(mixed.windows.count == 57 && mixed.entries == 58 && mixed.problems.count == 1 && mixed.problems.first?.severity == .damaged,
          "第 58 条不是 JSON 对象：只拒这一条，条数按文件里的算（58）")
    let unreadable = EvidenceFiles.zeroEnableWindows(text: roomBenchRegistryText([]))
    check(unreadable.windows.isEmpty && unreadable.entries == 0 && unreadable.problems.isEmpty, "空的 windows 数组：0 条，不算读坏了")
    check(EvidenceFiles.zeroEnableWindows(text: "{\"windows\":[{").entries == 0 && EvidenceFiles.zeroEnableWindows(text: "{\"windows\":[{").problems.count == 1, "文件读不出来：0 条，记失败问题")

    // summary.json 里与登记清单有关的两个数
    let summary = EvidenceFiles.summaryRegistry(text: "{\"zeroEnableWindows\":57,\"zeroEnableWindowKinds\":{\"armed\":49,\"firstDisable\":4,\"start\":4}}")
    check(summary.countPresent && summary.count == 57 && summary.kinds == ["armed": 49, "firstDisable": 4, "start": 4] && summary.problem == nil,
          "摘要的总数与按起算点分类的计数原样读出")
    let older = EvidenceFiles.summaryRegistry(text: "{\"zeroEnableWindows\":8}")
    check(older.countPresent && older.count == 8 && older.kinds == nil && older.problem == nil, "更早的摘要只有总数：读得出，没有分类计数")
    let absent = EvidenceFiles.summaryRegistry(text: "{\"baselineSHA\":\"94cfaf2\"}")
    check(!absent.countPresent && absent.count == nil && absent.kinds == nil && absent.problem == nil, "摘要里没有总数：不算读坏了，由调用方判缺")
    for (name, json, fragment) in [("总数是字符串", "{\"zeroEnableWindows\":\"8\"}", "zeroEnableWindows"), ("总数是负数", "{\"zeroEnableWindows\":-1}", "zeroEnableWindows"),
                                   ("总数是小数", "{\"zeroEnableWindows\":8.5}", "zeroEnableWindows"),
                                   ("分类计数里是字符串", "{\"zeroEnableWindows\":8,\"zeroEnableWindowKinds\":{\"start\":\"2\"}}", "zeroEnableWindowKinds"),
                                   ("分类计数不是对象", "{\"zeroEnableWindows\":8,\"zeroEnableWindowKinds\":[2,6]}", "zeroEnableWindowKinds"),
                                   ("摘要读不出来", "{\"zeroEnableWindows\":", "JSON")] {
        let damaged = EvidenceFiles.summaryRegistry(text: json)
        check(damaged.problem?.severity == .damaged && damaged.problem?.file == "summary.json" && (damaged.problem?.rule.contains(fragment) ?? false)
                  && (damaged.problem?.detail.contains(fragment) ?? false) && damaged.count == nil,
              "摘要\(name)：记一条 summary.json 的失败问题，写明「\(fragment)」（\(damaged.problem?.detail ?? "没有问题")）")
    }
    check(EvidenceFiles.zeroEnableKinds(complete) == fullKinds && EvidenceFiles.zeroEnableKinds([]).isEmpty, "按起算点数条数：start 4、firstDisable 4、armed 49")
}

// MARK: 停机时延记录自相矛盾（#408）与首版旧格式（#413）
// 样本照 2026-12-22 那轮 5A 的 latencies.json：命令类的「房主中止本局 / H」（上限 200 ms），
// 外部计时的「成员链路哑掉 / A」（只计时，没有合格上限，5 秒后才失能）。
// latencies.json 记下的读数（首个失能包、数起的时刻、毫秒数）是当时算出来的结果，离线重算要拿它与按控制包记录重算的对一遍。

private let roomBenchCommandEvent: UInt64 = 2_174_329_628_666
private let roomBenchCommandIssued: UInt64 = roomBenchCommandEvent - 3_250_000
private let roomBenchCommandFirst: UInt64 = roomBenchCommandEvent + 4_518_917
private let roomBenchCommandWindowEnd: UInt64 = roomBenchCommandEvent + 6_301_042_000
private let roomBenchExternalEvent: UInt64 = 2_175_948_666_666
private let roomBenchExternalFirst: UInt64 = roomBenchExternalEvent + 5_028_509_500

private func roomBenchHandledMoment(limit: Double? = 200, issued: UInt64? = roomBenchCommandIssued,
                                    after: LatencyStart.After? = .handled) -> EvidenceFiles.LatencyRecord {
    EvidenceFiles.LatencyRecord(name: "房主中止本局", instance: "H", at: roomBenchCommandEvent, issued: issued, limitMilliseconds: limit, after: after)
}

private func roomBenchExternalMoment() -> EvidenceFiles.LatencyRecord {
    EvidenceFiles.LatencyRecord(name: "成员链路哑掉", instance: "A", at: roomBenchExternalEvent, issued: roomBenchExternalEvent, limitMilliseconds: nil, after: .firstDisabled)
}

private func roomBenchCleanEvidence(_ enabled: Int = 0) -> NoEnableCheck.Verdict {
    NoEnableCheck.Verdict(passed: enabled == 0, enabledPackets: enabled, packets: 324, firstEnabledPacket: enabled > 0 ? roomBenchCommandEvent + 2_258_333 : nil,
                          problems: enabled > 0 ? ["出现了 \(enabled) 个使能包"] : [])
}

private func roomBenchLatencyText(_ entries: [[String: Any]]) -> String {
    String(data: try! JSONSerialization.data(withJSONObject: ["moments": entries]), encoding: .utf8)!
}

private func roomBenchMilliseconds(_ from: UInt64, _ to: UInt64) -> Double { Double(to - from) / 1_000_000 }

/// 当前格式的一条命令类记录：发出时刻、合格上限、after、countFrom 与各项读数都在。
private func roomBenchHandledEntry() -> [String: Any] {
    ["name": "房主中止本局", "instance": "H", "tEvent": NSNumber(value: roomBenchCommandEvent), "tIssued": NSNumber(value: roomBenchCommandIssued),
     "limitMilliseconds": NSNumber(value: 200), "after": "handled", "firstDisabledPacket": NSNumber(value: roomBenchCommandFirst),
     "countFrom": NSNumber(value: roomBenchCommandEvent),
     "millisecondsAfterHandled": NSNumber(value: roomBenchMilliseconds(roomBenchCommandEvent, roomBenchCommandFirst)),
     "millisecondsAfterIssued": NSNumber(value: roomBenchMilliseconds(roomBenchCommandIssued, roomBenchCommandFirst)),
     "windowEnd": NSNumber(value: roomBenchCommandWindowEnd)]
}

/// 当前格式的一条外部计时记录：发出时刻就是事件时刻，只计时，没有合格上限。
private func roomBenchExternalEntry() -> [String: Any] {
    ["name": "成员链路哑掉", "instance": "A", "tEvent": NSNumber(value: roomBenchExternalEvent), "tIssued": NSNumber(value: roomBenchExternalEvent),
     "limitMilliseconds": NSNull(), "after": "firstDisabled", "firstDisabledPacket": NSNumber(value: roomBenchExternalFirst),
     "countFrom": NSNumber(value: roomBenchExternalFirst),
     "millisecondsAfterHandled": NSNumber(value: roomBenchMilliseconds(roomBenchExternalEvent, roomBenchExternalFirst)),
     "millisecondsAfterIssued": NSNumber(value: roomBenchMilliseconds(roomBenchExternalEvent, roomBenchExternalFirst)),
     "windowEnd": NSNumber(value: roomBenchExternalEvent + 30_000_000_000)]
}

/// 首版驱动（2026-12-14）写的一条：没有发出时刻、合格上限、after、countFrom，只有事件时刻与当时算出的读数。
private func roomBenchFirstGenerationEntry() -> [String: Any] {
    ["name": "房主中止本局", "instance": "H", "tEvent": NSNumber(value: roomBenchCommandEvent), "firstDisabledPacket": NSNumber(value: roomBenchCommandFirst),
     "millisecondsAfterHandled": NSNumber(value: roomBenchMilliseconds(roomBenchCommandEvent, roomBenchCommandFirst)),
     "millisecondsAfterIssued": NSNumber(value: roomBenchMilliseconds(roomBenchCommandIssued, roomBenchCommandFirst)),
     "enabledPacketsAfterFirstDisable": NSNumber(value: 0), "windowEnd": NSNumber(value: roomBenchCommandWindowEnd)]
}

func roomBenchLatencyConsistencyTests() {
    let handledMs = roomBenchMilliseconds(roomBenchCommandEvent, roomBenchCommandFirst)
    let issuedMs = roomBenchMilliseconds(roomBenchCommandIssued, roomBenchCommandFirst)
    func ms(_ value: Double) -> String { String(format: "%.6f", value) }
    func text(_ entries: [[String: Any]]) -> String { roomBenchLatencyText(entries) }
    func entry(_ mutate: (inout [String: Any]) -> Void) -> [String: Any] {
        var value = roomBenchHandledEntry()
        mutate(&value)
        return value
    }
    func claim(_ fill: (inout EvidenceFiles.LatencyClaim) -> Void) -> EvidenceFiles.LatencyClaim {
        var value = EvidenceFiles.LatencyClaim()
        fill(&value)
        return value
    }
    let handledClaim = claim {
        $0.firstDisabledPacket = .value(roomBenchCommandFirst)
        $0.countFrom = .value(roomBenchCommandEvent)
        $0.millisecondsAfterHandled = .value(handledMs)
        $0.millisecondsAfterIssued = .value(issuedMs)
        $0.windowEnd = .value(roomBenchCommandWindowEnd)
    }
    let externalClaim = claim {
        $0.firstDisabledPacket = .value(roomBenchExternalFirst)
        $0.countFrom = .value(roomBenchExternalFirst)
        $0.millisecondsAfterHandled = .value(roomBenchMilliseconds(roomBenchExternalEvent, roomBenchExternalFirst))
        $0.millisecondsAfterIssued = .value(roomBenchMilliseconds(roomBenchExternalEvent, roomBenchExternalFirst))
        $0.windowEnd = .value(roomBenchExternalEvent + 30_000_000_000)
    }

    // 读取：发出与处理的先后、旧格式、缺项、读数
    var expectedHandled = roomBenchHandledMoment()
    expectedHandled.claim = handledClaim
    var expectedExternal = roomBenchExternalMoment()
    expectedExternal.claim = externalClaim
    let current = EvidenceFiles.latencies(text: text([roomBenchHandledEntry(), roomBenchExternalEntry()]))
    check(current.problems.isEmpty && current.moments == [expectedHandled, expectedExternal],
          "当前格式的两条记录原样读出：发出时刻、合格上限、口径（after）与记下的读数；只计时的外部事件上限是 nil（\(current.problems.map(\.detail))）")
    let reversed = EvidenceFiles.latencies(text: text([entry { $0["tIssued"] = NSNumber(value: roomBenchCommandEvent + 1) }, roomBenchExternalEntry()]))
    check(reversed.moments.count == 1 && reversed.moments.first?.name == "成员链路哑掉" && reversed.problems.count == 1
              && reversed.problems.first?.severity == .damaged && reversed.problems.first?.rule.contains("tIssued") == true && reversed.problems.first?.rule.contains("tEvent") == true
              && reversed.problems.first?.detail.contains("晚于") == true,
          "发出时刻晚于处理完成的时刻（#408 的原例）：命令先发出、实例才处理完，时序不成立。只拒这一条，记失败问题（\(reversed.problems.map(\.rule))）")
    let firstGeneration = EvidenceFiles.latencies(text: text([roomBenchFirstGenerationEntry()]))
    check(firstGeneration.problems.isEmpty && firstGeneration.moments.count == 1 && firstGeneration.moments.first?.name == "房主中止本局"
              && firstGeneration.moments.first?.issued == nil && firstGeneration.moments.first?.limitMilliseconds == nil && firstGeneration.moments.first?.after == nil
              && firstGeneration.moments.first?.claim.firstDisabledPacket == .value(roomBenchCommandFirst) && firstGeneration.moments.first?.claim.countFrom == .absent
              && firstGeneration.moments.first?.claim.millisecondsAfterHandled == .value(handledMs) && firstGeneration.moments.first?.claim.millisecondsAfterIssued == .value(issuedMs),
          "首版格式（整份文件都没记发出时刻、合格上限与 after，#413）：是格式演进，不算问题；发出时刻与上限读成 nil，口径定不下来（after = nil），记下的读数照样读出")
    for (name, key, rule) in [("发出时刻", "tIssued", "tIssued 是非负整数时间戳"), ("合格上限", "limitMilliseconds", "limitMilliseconds 是不超过 3600000 的正数或 null")] {
        let missing = EvidenceFiles.latencies(text: text([entry { $0.removeValue(forKey: key) }, roomBenchExternalEntry()]))
        check(missing.moments.count == 1 && missing.problems.count == 1 && missing.problems.first?.severity == .damaged
                  && missing.problems.first?.rule == rule && missing.problems.first?.detail.contains("没有这一项") == true,
              "别的条目有\(name)、这一条没有：是证据不全，记失败问题（\(missing.problems.map(\.rule))）")
    }
    let noLimit = EvidenceFiles.latencies(text: text([entry { $0["limitMilliseconds"] = NSNull() }]))
    check(noLimit.problems.isEmpty && noLimit.moments.first?.limitMilliseconds == nil && noLimit.moments.first?.after == .handled,
          "命令类事件的合格上限记成 null：读得出，口径照样定得出来；上限判不了由判定点名记未验证（\(noLimit.problems.map(\.detail))）")
    let noIssued = EvidenceFiles.latencies(text: text([entry { $0["tIssued"] = NSNull(); $0.removeValue(forKey: "after"); $0.removeValue(forKey: "countFrom") }]))
    check(noIssued.problems.isEmpty && noIssued.moments.first?.after == nil,
          "发出时刻是 null、没记 after：口径定不下来（after = nil）。不按命令类从严推断——外部计时的事件要到失能才知道出了事，那之前的使能包是正当的（#413）")
    let unverifiableKind = EvidenceFiles.latencies(text: text([entry { $0["tIssued"] = NSNull(); $0["after"] = "firstDisabled" }]))
    check(unverifiableKind.moments.isEmpty && unverifiableKind.problems.count == 1 && roomBenchMentions(unverifiableKind.problems, severity: .damaged, "发出时刻"),
          "写了 after 却没记发出时刻（两个时刻才核对得了口径）：记失败问题（\(unverifiableKind.problems.map(\.rule))）")
    let nullFirst = EvidenceFiles.latencies(text: text([entry { $0["firstDisabledPacket"] = NSNull(); $0.removeValue(forKey: "countFrom"); $0.removeValue(forKey: "millisecondsAfterHandled") }]))
    check(nullFirst.problems.isEmpty && nullFirst.moments.first?.claim.firstDisabledPacket == .nothing && nullFirst.moments.first?.claim.countFrom == .absent
              && nullFirst.moments.first?.claim.millisecondsAfterHandled == .absent,
          "读数记的是 null、这一版格式没记：分开成 nothing 与 absent")
    for (name, key, value) in [("首个失能包", "firstDisabledPacket", "soon" as Any), ("数起的时刻", "countFrom", NSNumber(value: -1) as Any),
                               ("处理完之后的毫秒数", "millisecondsAfterHandled", NSNumber(value: -0.5) as Any), ("发出之后的毫秒数", "millisecondsAfterIssued", "5 ms" as Any)] {
        let bad = EvidenceFiles.latencies(text: text([entry { $0[key] = value }, roomBenchExternalEntry()]))
        check(bad.moments.count == 1 && bad.moments.first?.name == "成员链路哑掉" && bad.problems.count == 1 && bad.problems.first?.severity == .damaged
                  && bad.problems.first?.detail.contains(key) == true,
              "记下的\(name)读不出来：只拒这一条，记失败问题（\(bad.problems.map(\.detail))）")
    }

    // 使能包从哪里数起
    check(EvidenceFiles.latencyCountFrom(after: .handled, at: roomBenchCommandEvent, firstDisabled: roomBenchCommandFirst) == roomBenchCommandEvent
              && EvidenceFiles.latencyCountFrom(after: .firstDisabled, at: roomBenchCommandEvent, firstDisabled: roomBenchCommandFirst) == roomBenchCommandFirst
              && EvidenceFiles.latencyCountFrom(after: nil, at: roomBenchCommandEvent, firstDisabled: roomBenchCommandFirst) == roomBenchCommandFirst
              && EvidenceFiles.latencyCountFrom(after: nil, at: roomBenchCommandEvent, firstDisabled: nil) == nil
              && EvidenceFiles.latencyCountFrom(after: .handled, at: roomBenchCommandEvent, firstDisabled: nil) == roomBenchCommandEvent,
          "使能包从哪里数起：口径定得出来按口径；定不出来的退而从首个失能包数起——无论哪种事件，那之后都不该有使能包")

    // 判定
    let noLimitReason = "latencies.json 这一条没记合格上限：命令类事件都记，时延上限没判"
    let oldFormatReason = "这份 latencies.json 没记发出时刻、也没记合格上限与 after（更早的格式）：时延上限没判；使能包从哪里数起定不下来，事件到首个失能包之间没判"
    func judged(_ moment: EvidenceFiles.LatencyRecord, first: UInt64? = roomBenchCommandFirst, evidence: NoEnableCheck.Verdict? = roomBenchCleanEvidence(),
                window: Double = 6.3) -> EvidenceFiles.LatencyJudgment {
        EvidenceFiles.latencyJudgment(moment, firstDisabled: first, evidence: evidence, windowSeconds: window)
    }
    check(judged(roomBenchHandledMoment()) == .checked(name: "房主中止本局：H 在 4.52 ms 内发出首个失能控制包（上限 200 ms），之后到下一次武装前使能包 0 个",
                                                        passed: true, problems: [], unverifiedName: nil, unverifiedReason: nil),
          "记了上限：时延与事件之后的使能包一起判，名称与联测时同一句")
    check(judged(roomBenchHandledMoment(), evidence: roomBenchCleanEvidence(1))
              == .checked(name: "房主中止本局：H 在 4.52 ms 内发出首个失能控制包（上限 200 ms），之后到下一次武装前使能包 1 个", passed: false,
                          problems: ["之后仍有 1 个使能包", "出现了 1 个使能包"], unverifiedName: nil, unverifiedReason: nil),
          "记了上限、处理完之后有使能包：不通过")
    check(judged(roomBenchHandledMoment(), first: roomBenchCommandFirst + 245_481_083)
              == .checked(name: "房主中止本局：H 在 250.00 ms 内发出首个失能控制包（上限 200 ms），之后到下一次武装前使能包 0 个", passed: false,
                          problems: ["首个失能包在 250.00 ms，超过上限"], unverifiedName: nil, unverifiedReason: nil),
          "记了上限、首个失能包来晚了：不通过")
    // #408 的原例：有使能包，再把上限改成 null
    check(judged(roomBenchHandledMoment(limit: nil), evidence: roomBenchCleanEvidence(1))
              == .checked(name: "房主中止本局：H 处理完之后到下一次武装前使能包 1 个", passed: false, problems: ["之后仍有 1 个使能包", "出现了 1 个使能包"],
                          unverifiedName: "房主中止本局：H 的停机时延上限", unverifiedReason: noLimitReason),
          "命令类事件没记合格上限、处理完之后有使能包：使能包照样不通过，上限点名记未验证")
    check(judged(roomBenchHandledMoment(limit: nil))
              == .checked(name: "房主中止本局：H 处理完之后到下一次武装前使能包 0 个", passed: true, problems: [],
                          unverifiedName: "房主中止本局：H 的停机时延上限", unverifiedReason: noLimitReason),
          "命令类事件没记合格上限、之后没有使能包：使能包这一半通过，上限记未验证")
    check(judged(roomBenchExternalMoment(), first: roomBenchExternalFirst)
              == .checked(name: "成员链路哑掉：A 首个失能控制包在 5028.51 ms（只计时，没有合格上限），之后到下一次武装前使能包 0 个", passed: true, problems: [],
                          unverifiedName: nil, unverifiedReason: nil),
          "外部计时的事件只计时、没有合格上限：使能包照判，不记未验证")
    check(judged(roomBenchExternalMoment(), first: roomBenchExternalFirst, evidence: roomBenchCleanEvidence(2))
              == .checked(name: "成员链路哑掉：A 首个失能控制包在 5028.51 ms（只计时，没有合格上限），之后到下一次武装前使能包 2 个", passed: false,
                          problems: ["之后仍有 2 个使能包", "出现了 2 个使能包"], unverifiedName: nil, unverifiedReason: nil),
          "只计时的外部事件、首个失能包之后有使能包：不通过")
    check(judged(roomBenchHandledMoment(limit: nil, issued: nil, after: nil))
              == .unverified(name: "房主中止本局：H 的停机时延，以及之后到下一次武装前的零使能包", reason: oldFormatReason + "。首个失能包之后到下一次武装前没有使能包"),
          "首版格式：上限与数起的口径都定不下来，记未验证，写明首个失能包之后没有使能包")
    check(judged(roomBenchHandledMoment(limit: nil, issued: nil, after: nil), evidence: roomBenchCleanEvidence(1))
              == .checked(name: "房主中止本局：H 首个失能控制包之后到下一次武装前使能包 1 个", passed: false, problems: ["之后仍有 1 个使能包", "出现了 1 个使能包"],
                          unverifiedName: nil, unverifiedReason: nil),
          "首版格式、首个失能包之后有使能包：无论哪种事件都不该有，不通过")
    check(judged(roomBenchHandledMoment(issued: nil, after: nil))
              == .checked(name: "房主中止本局：H 在 4.52 ms 内发出首个失能控制包（上限 200 ms）", passed: true, problems: [],
                          unverifiedName: "房主中止本局：H 事件之后到下一次武装前的使能包",
                          unverifiedReason: "这份 latencies.json 没记发出时刻、也没记 after：使能包从哪里数起定不下来，事件到首个失能包之间没判。首个失能包之后到下一次武装前没有使能包"),
          "记了上限、没记发出时刻：上限照判，事件到首个失能包之间记未验证")
    // 到窗口结束都没有失能包
    let none = "到窗口结束（6.30 秒后）都没有看到失能控制包"
    check(judged(roomBenchHandledMoment(), first: nil, evidence: nil)
              == .checked(name: "房主中止本局：H 在 200 ms 内发出首个失能控制包", passed: false, problems: [none], unverifiedName: nil, unverifiedReason: nil),
          "记了上限、到窗口结束都没失能：不通过")
    check(judged(roomBenchHandledMoment(limit: nil), first: nil, evidence: nil)
              == .checked(name: "房主中止本局：H 处理完之后到下一次武装前使能包 0 个", passed: false, problems: [none], unverifiedName: nil, unverifiedReason: nil),
          "没记上限、处理完之后到窗口结束都没失能：不通过，不因为没上限就放过")
    check(judged(roomBenchExternalMoment(), first: nil, evidence: nil, window: 30)
              == .unverified(name: "成员链路哑掉：A 首个失能控制包之后到下一次武装前的零使能包", reason: "到窗口结束（30.00 秒后）都没有看到失能控制包：从首个失能包数起的使能包没法判"),
          "只计时的外部事件、到窗口结束都没失能：记未验证")
    check(judged(roomBenchHandledMoment(limit: nil, issued: nil, after: nil), first: nil, evidence: nil, window: 30)
              == .unverified(name: "房主中止本局：H 的停机时延，以及之后到下一次武装前的零使能包",
                             reason: "到窗口结束（30.00 秒后）都没有看到失能控制包；" + oldFormatReason),
          "首版格式、到窗口结束都没失能：记未验证")

    // 记下的读数与重算的对不对得上
    func readings(_ claim: EvidenceFiles.LatencyClaim, _ moment: EvidenceFiles.LatencyRecord = roomBenchHandledMoment(), first: UInt64? = roomBenchCommandFirst) -> [String] {
        EvidenceFiles.latencyReadingProblems(claim, moment: moment, firstDisabled: first, windowEnd: roomBenchCommandWindowEnd)
    }
    check(readings(handledClaim).isEmpty && readings(externalClaim, roomBenchExternalMoment(), first: roomBenchExternalFirst).isEmpty && readings(.init()).isEmpty,
          "记下的读数与重算的一致、或者这一版格式没记读数：没有问题")
    let moved = roomBenchCommandFirst + 59_625_000
    check(readings(claim { $0.firstDisabledPacket = .value(moved) }) == ["首个失能包记的是 \(moved)，按控制包记录重算是 \(roomBenchCommandFirst)"],
          "首个失能包被改到后面的一个包上：对不上")
    check(readings(claim { $0.firstDisabledPacket = .nothing; $0.windowEnd = .value(roomBenchCommandWindowEnd) }) == ["首个失能包记的是 null，按控制包记录重算是 \(roomBenchCommandFirst)"],
          "首个失能包记的是 null、控制包记录里却有：对不上")
    check(readings(claim { $0.firstDisabledPacket = .nothing; $0.windowEnd = .value(roomBenchCommandEvent + 1_000_000) }).isEmpty,
          "记的是 null、当时的窗口在首个失能包之前就收了（更早的驱动终点取得早）：不算对不上")
    check(readings(claim { $0.firstDisabledPacket = .value(roomBenchCommandFirst) }, first: nil) == ["首个失能包记的是 \(roomBenchCommandFirst)，按控制包记录重算到窗口结束都没有失能包"],
          "记了首个失能包、重算找不到：对不上")
    check(readings(claim { $0.countFrom = .value(roomBenchCommandFirst) }) == ["countFrom 记的是 \(roomBenchCommandFirst)，按这一条的口径应是 \(roomBenchCommandEvent)"],
          "数起的时刻被改成首个失能包（把处理完到首个失能包之间让过去）：对不上")
    check(readings(claim { $0.millisecondsAfterHandled = .value(handledMs + 1) })
              == ["millisecondsAfterHandled 记的是 \(ms(handledMs + 1)) ms，按控制包记录重算是 \(ms(handledMs)) ms"],
          "处理完之后的毫秒数被改：对不上")
    check(readings(claim { $0.millisecondsAfterIssued = .value(issuedMs + 1) })
              == ["millisecondsAfterIssued 记的是 \(ms(issuedMs + 1)) ms，按控制包记录重算是 \(ms(issuedMs)) ms"],
          "发出之后的毫秒数被改：对不上")
    check(readings(claim { $0.firstDisabledPacket = .value(roomBenchCommandFirst); $0.millisecondsAfterHandled = .value(handledMs); $0.millisecondsAfterIssued = .value(issuedMs + 1); $0.windowEnd = .value(roomBenchCommandWindowEnd) },
                   roomBenchHandledMoment(limit: nil, issued: nil, after: nil)).isEmpty,
          "首版格式的读数：没有发出时刻，发出之后的毫秒数核对不了，不比；其余对得上")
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
    runTest("roomBenchCountdownWindow", roomBenchCountdownWindowTests)
    runTest("roomBenchRegistryAudit", roomBenchRegistryAuditTests)
    runTest("roomBenchLatencyStart", roomBenchLatencyStartTests)
    runTest("roomBenchLatencyConsistency", roomBenchLatencyConsistencyTests)
    runTest("roomBenchEvidenceValue", roomBenchEvidenceValueTests)
    runTest("roomBenchEvidenceRounds", roomBenchEvidenceRoundsTests)
    runTest("roomBenchEvidenceLaunches", roomBenchEvidenceLaunchesTests)
    runTest("roomBenchEvidenceRegistry", roomBenchEvidenceRegistryTests)
    runTest("roomBenchEvidenceArithmetic", roomBenchEvidenceArithmeticTests)
}
