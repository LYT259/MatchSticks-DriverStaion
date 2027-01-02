import Foundation
import Darwin
import IOKit

private typealias IOHIDEventSystemClientRef = OpaquePointer
private typealias IOHIDServiceClientRef = OpaquePointer
private typealias IOHIDEventRef = OpaquePointer

@_silgen_name("IOHIDEventSystemClientCreate")
private func IOHIDEventSystemClientCreate(_ allocator: CFAllocator?) -> IOHIDEventSystemClientRef?
@_silgen_name("IOHIDEventSystemClientSetMatching")
private func IOHIDEventSystemClientSetMatching(_ client: IOHIDEventSystemClientRef, _ matching: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices")
private func IOHIDEventSystemClientCopyServices(_ client: IOHIDEventSystemClientRef) -> CFArray?
@_silgen_name("IOHIDServiceClientCopyProperty")
private func IOHIDServiceClientCopyProperty(_ service: IOHIDServiceClientRef, _ property: CFString) -> CFString?
@_silgen_name("IOHIDServiceClientCopyEvent")
private func IOHIDServiceClientCopyEvent(_ service: IOHIDServiceClientRef, _ type: Int64,
                                         _ options: Int32, _ timeout: Int64) -> IOHIDEventRef?
@_silgen_name("IOHIDEventGetFloatValue")
private func IOHIDEventGetFloatValue(_ event: IOHIDEventRef, _ field: Int32) -> Double

enum MacCPUTicks {
    static func read() -> [[UInt64]]? {
        var count = natural_t()
        var info: processor_info_array_t?
        var infoCount = mach_msg_type_number_t()
        let result = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                        &count, &info, &infoCount)
        guard result == KERN_SUCCESS, let info else { return nil }
        let raw = Array(UnsafeBufferPointer(start: info, count: Int(infoCount)))
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                      vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.size))
        guard Int(count) > 0, Int(infoCount) >= Int(count) * 4 else { return nil }
        return (0..<Int(count)).map { core in
            (0..<4).map { state in UInt64(UInt32(bitPattern: raw[core * 4 + state])) }
        }
    }
}

enum MacMemorySource {
    static func read() -> MacMemoryStatus? {
        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &statistics) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize = vm_size_t()
        guard result == KERN_SUCCESS, host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else { return nil }
        return MacMemoryStatus(statistics: statistics, pageSize: UInt64(pageSize),
                               physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }
}

enum MacGPUSource {
    static func read() -> MacGPUStatus? {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            var properties: Unmanaged<CFMutableDictionary>?
            let result = IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0)
            IOObjectRelease(service)
            guard result == KERN_SUCCESS,
                  let dictionary = properties?.takeRetainedValue() as? [String: Any],
                  let status = MacGPUStatus(properties: dictionary) else { continue }
            return status
        }
        return nil
    }
}

final class MacTemperatureSource {
    private let client: IOHIDEventSystemClientRef?

    init() {
        client = IOHIDEventSystemClientCreate(kCFAllocatorDefault)
        if let client {
            _ = IOHIDEventSystemClientSetMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        }
    }

    deinit {
        if let client {
            Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(client)).release()
        }
    }

    func read() -> [MacTemperatureReading] {
        guard let client, let services = IOHIDEventSystemClientCopyServices(client) else { return [] }
        var readings: [String: MacTemperatureReading] = [:]
        for index in 0..<CFArrayGetCount(services) {
            let service = unsafeBitCast(CFArrayGetValueAtIndex(services, index), to: IOHIDServiceClientRef.self)
            guard let product = IOHIDServiceClientCopyProperty(service, "Product" as CFString),
                  let event = IOHIDServiceClientCopyEvent(service, 15, 0, 0) else { continue }
            let value = IOHIDEventGetFloatValue(event, 15 << 16)
            Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(event)).release()
            let name = String(product)
            if let reading = MacTemperatureReading(name: name, rawValue: value) {
                readings[name] = reading
            }
        }
        return readings.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

enum MacProcessMemorySource {
    /// 直接通过 libproc（proc_listallpids / proc_pidinfo / proc_pidpath）采集进程常驻内存，
    /// 避免后台每 5 秒 fork/exec `/bin/ps` 子进程。
    static func read() -> [MacProcessMemory] {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimatedCount) + 64)
        let bufferSize = Int32(pids.count * MemoryLayout<pid_t>.size)
        // proc_listallpids 返回 PID 个数（非字节数；与 proc_listpids 不同）。
        let actualCount = proc_listallpids(&pids, bufferSize)
        guard actualCount > 0 else { return [] }
        let pidCount = min(pids.count, Int(actualCount))
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let taskInfoSize = Int32(MemoryLayout<proc_taskinfo>.size)
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var nameBuffer = [CChar](repeating: 0, count: 256)
        var results: [MacProcessMemory] = []
        results.reserveCapacity(pidCount)
        for index in 0..<pidCount {
            let pid = pids[index]
            guard pid > 0 else { continue }
            var info = proc_taskinfo()
            guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, taskInfoSize) == taskInfoSize else { continue }
            let rawName: String
            if proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 {
                rawName = String(cString: pathBuffer)
            } else if proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0 {
                rawName = String(cString: nameBuffer)
            } else {
                continue
            }
            let displayName = MacProcessMemory.processDisplayName(from: rawName)
            guard !displayName.isEmpty else { continue }
            results.append(MacProcessMemory(
                pid: pid,
                name: displayName,
                residentBytes: info.pti_resident_size,
                isCurrentProcess: pid == currentPID
            ))
        }
        return results.sorted { $0.residentBytes > $1.residentBytes }
    }
}
