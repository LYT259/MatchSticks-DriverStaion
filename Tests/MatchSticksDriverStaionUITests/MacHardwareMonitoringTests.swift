import Foundation
import Darwin

private struct MacHistoryTestPoint {
    let timestamp: Date
}

@MainActor
func macHardwareMonitoringTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let previous = [
        [UInt64(0), 0, 1000, 0],
        [100, 0, 900, 0],
        [10, 20, 970, 0],
    ]
    let current = [
        [UInt64(50), 50, 1050, 0],
        [100, 100, 900, 0],
        [10, 20, 970, 0],
    ]
    let loads = MacHardwareMath.cpuPercentages(previous: previous, current: current)
    check(loads.count == 3, "CPU delta keeps the available core count")
    check(abs(loads[0] - 200.0 / 3.0) < 0.0001, "CPU delta excludes idle ticks for each core")
    check(abs(loads[1] - 100) < 0.0001, "CPU delta supports a fully busy core")
    check(loads[2] == 0, "CPU delta without elapsed ticks returns zero instead of NaN")
    check(MacHardwareMath.cpuPercentages(previous: previous, current: []).isEmpty,
          "CPU delta handles a temporarily unavailable processor sample")

    let now = Date(timeIntervalSince1970: 10_000)
    let points = [-601, -600, -599, 0, 1].map { MacHistoryTestPoint(timestamp: now.addingTimeInterval($0)) }
    let trimmed = MacHardwareMath.trimmed(points, at: now) { $0.timestamp }
    check(trimmed.map(\.timestamp) == [now.addingTimeInterval(-600), now.addingTimeInterval(-599), now],
          "Mac history keeps exactly the latest 600 seconds and excludes future samples")

    let gpu = MacGPUStatus(properties: [
        "model": "Apple M5 Pro",
        "gpu-core-count": 16,
        "PerformanceStatistics": [
            "Device Utilization %": 21,
            "Renderer Utilization %": 20,
            "Tiler Utilization %": 10,
            "In use system memory": UInt64(512 * 1024 * 1024),
        ],
    ])
    check(gpu?.coreCount == 16 && gpu?.model == "Apple M5 Pro", "GPU registry parsing preserves model and core count")
    check(gpu?.deviceUtilization == 21 && gpu?.rendererUtilization == 20 && gpu?.tilerUtilization == 10,
          "GPU registry parsing reads device, renderer and tiler utilization")
    check(gpu?.perCoreUtilization.isEmpty == true, "GPU registry parsing never invents per-core percentages")
    check(gpu?.memoryBytes == UInt64(512 * 1024 * 1024), "GPU registry parsing reads active unified memory")

    let processes = MacProcessMemory.parsePSOutput("""
      20 1024 /Applications/Driver Station.app/Contents/MacOS/Driver Station
      10 2048 /Applications/Example.app/Contents/MacOS/Example App
      malformed
      30 nope /Applications/Bad.app/Contents/MacOS/Bad
    """, currentPID: 20)
    check(processes.count == 2 && processes[0].pid == 10 && processes[1].pid == 20,
          "Process memory parsing skips malformed rows and sorts by resident bytes")
    check(processes[0].name == "Example App" && processes[1].isCurrentProcess,
          "Process memory parsing preserves display names and identifies Driver Station")
    check(MacProcessMemory.processDisplayName(from: "/Applications/MatchSticks Driver Station.app/Contents/MacOS/MatchSticksDriverStaion") == "MatchSticksDriverStaion",
          "processDisplayName extracts basename without filesystem stat")
    check(MacProcessMemory.processDisplayName(from: "/usr/bin/yes/") == "yes",
          "processDisplayName strips trailing slashes")
    check(MacProcessMemory.processDisplayName(from: "kernel_task") == "kernel_task",
          "processDisplayName preserves bare process names")
    check(MacProcessMemory.processDisplayName(from: "/") == "/",
          "processDisplayName preserves root path fallback")

    let backwards = MacHardwareMath.cpuPercentages(previous: current, current: previous)
    check(backwards.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 100 },
          "CPU tick regression never yields a negative or non-finite percentage")

    var statistics = vm_statistics64()
    statistics.free_count = 400
    statistics.active_count = 1_000
    statistics.inactive_count = 500
    statistics.wire_count = 200
    statistics.internal_page_count = 800
    statistics.purgeable_count = 100
    statistics.speculative_count = 50
    statistics.compressor_page_count = 300
    let memory = MacMemoryStatus(statistics: statistics, pageSize: 4_096, physicalMemory: 10_000 * 4_096)!
    check(memory.appBytes == 700 * 4_096 && memory.wiredBytes == 200 * 4_096 &&
          memory.compressedBytes == 300 * 4_096,
          "Memory categories use internal pages once and do not add active or speculative pages again")
    check(memory.usedBytes == 1_200 * 4_096 && memory.availableBytes == 900 * 4_096 &&
          memory.totalBytes == 10_000 * 4_096,
          "Memory used and available totals are derived from real counters")
    check(MacMemoryStatus(statistics: statistics, pageSize: 0, physicalMemory: 0) == nil,
          "Invalid page geometry is unavailable rather than a fabricated memory value")

    check(MacTemperatureReading(name: "PMU tdie1", rawValue: 47.25)?.celsius == 47.25,
          "A real HID temperature reading is retained")
    for invalid in [Double.nan, .infinity, -9_200, -50, 180] {
        check(MacTemperatureReading(name: "invalid", rawValue: invalid) == nil,
              "Invalid HID temperature \(invalid) is excluded")
    }
    let temperatures = [
        MacTemperatureReading(name: "PMU tdie1", rawValue: 43)!,
        MacTemperatureReading(name: "PMU tdie2", rawValue: 48)!,
        MacTemperatureReading(name: "PMU tcal", rawValue: 38)!,
        MacTemperatureReading(name: "NAND CH0 temp", rawValue: 35)!,
        MacTemperatureReading(name: "gas gauge battery", rawValue: 30)!,
    ]
    check(temperatures.socMaximumCelsius == 48 && temperatures.ssdCelsius == 35 &&
          temperatures.batteryCelsius == 30,
          "Temperature summaries retain their actual sensor boundaries without guessing CPU or GPU mappings")

    let suiteName = TestSettingsSuite.register("org.ghfrc.driverstation.test.mac-history")
    let suite = UserDefaults(suiteName: suiteName)!
    defer { TestSettingsSuite.delete(suiteName) }
    let historyModel = DSModel(settingsDefaults: suite, persistenceEnabled: false)
    let sampled = MacStatusSnapshot(systemCPUPercent: 12.5, coreCPUPercentages: [10, 20],
                                    processMemoryMB: 128, memory: memory, gpu: gpu,
                                    temperatures: temperatures, processes: processes,
                                    batteryPercent: 74, onAC: true, isCharging: true, sampledAt: now)
    historyModel.recordMacStatusSample(sampled)
    check(historyModel.macCPUHistory.count == 1 && historyModel.macCPUHistory[0].loads == [10, 20],
          "A Mac sample records the real per-core CPU loads")
    check(historyModel.macGPUHistory.count == 1 && historyModel.macGPUHistory[0].deviceUtilization == 21,
          "A Mac sample records the GPU history when the registry is available")
    check(historyModel.macTemperatureHistory[0].readings.count == temperatures.count &&
          historyModel.macBatteryHistory[0].onAC && historyModel.macBatteryHistory[0].percent == 74 &&
          historyModel.macBatteryHistory[0].charging == true,
          "A Mac sample retains temperatures, the battery charging state and AC power state")
    historyModel.recordMacStatusSample(MacStatusSnapshot(systemCPUPercent: 30,
                                                          processMemoryMB: 140,
                                                          sampledAt: now.addingTimeInterval(1)))
    check(historyModel.macGPUHistory.count == 1 && historyModel.macTemperatureHistory.count == 1 &&
          historyModel.macBatteryHistory.count == 1,
          "Unavailable GPU, temperature and battery readings do not become fake zero-valued history")
    historyModel.recordMacStatusSample(MacStatusSnapshot(systemCPUPercent: 1, processMemoryMB: 1,
                                                          sampledAt: now.addingTimeInterval(601)))
    check(historyModel.macCPUHistory.map(\.timestamp) == [now.addingTimeInterval(1), now.addingTimeInterval(601)],
          "Mac history drops expired samples and retains the 600-second boundary (actual \(historyModel.macCPUHistory.map(\.timestamp)))")
    historyModel.recordCANSample(utilization: 0.5, connected: false, at: now)
    check(historyModel.canHistory.isEmpty, "Disconnected CAN readings do not create a misleading zero history")
    historyModel.recordCANSample(utilization: nil, connected: true, at: now)
    check(historyModel.canHistory.isEmpty, "Missing CAN readings do not create a misleading zero history")
    historyModel.recordCANSample(utilization: 0.2, connected: true, at: now.addingTimeInterval(-3_601))
    historyModel.recordCANSample(utilization: 0.3, connected: true, at: now.addingTimeInterval(-3_600))
    historyModel.recordCANSample(utilization: 0.4, connected: true, at: now)
    check(historyModel.canHistory.count == 2
          && abs(historyModel.canHistory[0].utilization - 30) < 0.001
          && abs(historyModel.canHistory[1].utilization - 40) < 0.001,
          "CAN history converts 0–1 ratios to 0–100 percentages and keeps the last hour")

    // #709：原生 libproc 进程内存采样（零 /bin/ps 子进程）应包含当前进程、父进程与完整可读进程集（不得按 /4 截断）
    let liveProcesses = MacProcessMemorySource.read()
    let currentPID = ProcessInfo.processInfo.processIdentifier
    let parentPID = getppid()
    check(!liveProcesses.isEmpty, "#709 原生 libproc 进程采样返回非空进程列表")
    check(liveProcesses.contains { $0.pid == currentPID && $0.isCurrentProcess && $0.residentBytes > 0 },
          "#709 原生 libproc 进程采样包含当前进程且常驻内存 > 0")
    // 独立核对：若父进程对当前用户可读（proc_pidinfo 成功且有路径或进程名），则必须出现在采样结果中
    var parentInfo = proc_taskinfo()
    let taskInfoSize = Int32(MemoryLayout<proc_taskinfo>.size)
    if parentPID > 0, proc_pidinfo(parentPID, PROC_PIDTASKINFO, 0, &parentInfo, taskInfoSize) == taskInfoSize {
        check(liveProcesses.contains { $0.pid == parentPID },
              "#709 原生 libproc 进程采样包含父进程 pid=\(parentPID)（未因 proc_listallpids 返回值误除 4 截断）")
    }
    // 独立核对完整 proc_listallpids 可读数量：不得丢弃后 75% 进程
    let estPids = proc_listallpids(nil, 0)
    if estPids > 0 {
        var allPids = [pid_t](repeating: 0, count: Int(estPids) + 64)
        let actualPids = proc_listallpids(&allPids, Int32(allPids.count * MemoryLayout<pid_t>.size))
        let totalPids = min(allPids.count, max(0, Int(actualPids)))
        var tailReadablePID: pid_t?
        let tailStart = totalPids / 2
        if tailStart < totalPids {
            var pBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            var nBuf = [CChar](repeating: 0, count: 256)
            for idx in tailStart..<totalPids {
                let candidate = allPids[idx]
                guard candidate > 0 else { continue }
                var info = proc_taskinfo()
                guard proc_pidinfo(candidate, PROC_PIDTASKINFO, 0, &info, taskInfoSize) == taskInfoSize else { continue }
                let hasName = proc_pidpath(candidate, &pBuf, UInt32(pBuf.count)) > 0
                    || proc_name(candidate, &nBuf, UInt32(nBuf.count)) > 0
                if hasName {
                    tailReadablePID = candidate
                    break
                }
            }
        }
        if let tailReadablePID {
            check(liveProcesses.contains { $0.pid == tailReadablePID },
                  "#709 原生 libproc 进程采样覆盖后半段 pid=\(tailReadablePID)（totalPids=\(totalPids), sampled=\(liveProcesses.count)）")
        }
    }
    let sortedDescending = zip(liveProcesses, liveProcesses.dropFirst()).allSatisfy { $0.residentBytes >= $1.residentBytes }
    check(sortedDescending, "#709 原生 libproc 进程采样按 residentBytes 降序排列")

    // #709：NetworkPathMonitor stop() 幂等安全
    let pathMon = NetworkPathMonitor()
    pathMon.start()
    pathMon.stop()
    pathMon.stop()
    check(true, "#709 NetworkPathMonitor 重复 stop() 安全无崩溃")
}
