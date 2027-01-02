import Foundation

// MARK: - 抓包录制 / 回放（报告 §6 决策 3「录制即测试」、§9 Phase 0 关键路径）
//
// .dsrec 格式（自描述、追加写）：
//   Header: "GHDSREC1" (8 字节)
//   注意：魔数属格式契约，品牌改名后保持 "GHDSREC1"——旧录制文件仍可回放。
//   记录:   [t 相对秒 f32 BE][direction u8][len u32 BE][payload]
// 用途：
//   - DS 侧录制真实 roboRIO 收发包 → 离线回归（无硬件时的协议回归基准）
//   - 模拟器 --replay 模式按录制应答回放 → DS 端解析行为与真机逐字节一致

public enum RecordedDirection: UInt8, Sendable, CaseIterable {
    case controlOut = 0   // DS → robot 控制包（UDP 1110）
    case responseIn = 1   // robot → DS 应答包（UDP 1150）
    case tcpOut = 2       // DS → robot TCP 帧
    case tcpIn = 3        // robot → DS TCP 帧
}

public final class PacketRecorder: @unchecked Sendable {
    public static let magic = "GHDSREC1"
    private static let maxBufferedBytes = 4 * 1024 * 1024
    private static let maxBufferedRecords = 8192

    private let handle: FileHandle
    private let start = Date()
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "matchsticks.driverstaion.packet-recorder", qos: .utility)
    private let ioQueueKey = DispatchSpecificKey<Bool>()

    // 下列字段由 lock 保护
    private var closed = false
    private var ioFailed = false
    private var pendingData = Data()
    private var pendingCount = 0
    private var drainScheduled = false

    // 仅在 ioQueue 上访问
    private var handleClosed = false

    public init(fileURL: URL) throws {
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: fileURL) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        do {
            try handle.write(contentsOf: Data(PacketRecorder.magic.utf8))
        } catch {
            try? handle.close()
            throw error
        }
        self.handle = handle
        ioQueue.setSpecific(key: ioQueueKey, value: true)
    }

    public func record(_ direction: RecordedDirection, _ payload: Data) {
        let relativeSeconds = Float(-start.timeIntervalSinceNow)
        let recordSize = 9 + payload.count
        var shouldSchedule = false

        lock.lock()
        if !closed && !ioFailed
            && pendingCount < Self.maxBufferedRecords
            && pendingData.count + recordSize <= Self.maxBufferedBytes {
            let tBits = relativeSeconds.bitPattern
            let len = UInt32(payload.count)
            pendingData.reserveCapacity(pendingData.count + recordSize)
            pendingData.append(UInt8((tBits >> 24) & 0xFF))
            pendingData.append(UInt8((tBits >> 16) & 0xFF))
            pendingData.append(UInt8((tBits >> 8) & 0xFF))
            pendingData.append(UInt8(tBits & 0xFF))
            pendingData.append(direction.rawValue)
            pendingData.append(UInt8((len >> 24) & 0xFF))
            pendingData.append(UInt8((len >> 16) & 0xFF))
            pendingData.append(UInt8((len >> 8) & 0xFF))
            pendingData.append(UInt8(len & 0xFF))
            pendingData.append(payload)
            pendingCount += 1
            if !drainScheduled {
                drainScheduled = true
                shouldSchedule = true
            }
        }
        lock.unlock()

        if shouldSchedule {
            ioQueue.async { [weak self] in
                self?.drainOnIOQueue()
            }
        }
    }

    /// 同步排空当前已入队的全部记录到磁盘（不关闭句柄；供测试或关键同步点使用）。
    public func flush() {
        runOnIOQueueSync {
            self.drainOnIOQueue()
        }
    }

    /// 关闭录制器：立即拒收新记录，并同步等待所有已接收记录写盘后再关闭文件句柄（保 #399 零截断）。
    public func close() {
        lock.lock()
        closed = true
        lock.unlock()
        runOnIOQueueSync {
            self.drainOnIOQueue()
            if !self.handleClosed {
                self.handleClosed = true
                try? self.handle.close()
            }
        }
    }

    private func runOnIOQueueSync(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: ioQueueKey) == true {
            body()
        } else {
            ioQueue.sync(execute: body)
        }
    }

    private func drainOnIOQueue() {
        while true {
            lock.lock()
            if ioFailed || pendingData.isEmpty {
                pendingData.removeAll(keepingCapacity: false)
                pendingCount = 0
                drainScheduled = false
                lock.unlock()
                return
            }
            var batch = Data()
            swap(&batch, &pendingData)
            pendingCount = 0
            lock.unlock()

            guard !handleClosed else {
                lock.lock()
                ioFailed = true
                closed = true
                pendingData.removeAll(keepingCapacity: false)
                pendingCount = 0
                drainScheduled = false
                lock.unlock()
                return
            }
            do {
                try handle.write(contentsOf: batch)
            } catch {
                handleClosed = true
                try? handle.close()
                lock.lock()
                ioFailed = true
                closed = true
                pendingData.removeAll(keepingCapacity: false)
                pendingCount = 0
                drainScheduled = false
                lock.unlock()
                return
            }
        }
    }

    deinit { close() }
}

// MARK: 回放源

public struct ReplayRecord: Sendable, Equatable {
    public var time: Double
    public var direction: RecordedDirection
    public var payload: Data
}

public enum ReplayError: Error, Equatable {
    case badMagic
    case truncated
}

public struct ReplaySource {
    public private(set) var records: [ReplayRecord]

    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 8, String(decoding: bytes[0..<8], as: UTF8.self) == PacketRecorder.magic else {
            throw ReplayError.badMagic
        }
        var r = ByteReader(Data(bytes[8...]))
        var out: [ReplayRecord] = []
        while r.remaining > 0 {
            guard let t = r.f32be(), let dirRaw = r.u8(), let len = r.u32be(),
                  let dir = RecordedDirection(rawValue: dirRaw),
                  let payload = r.bytes(Int(len)) else { throw ReplayError.truncated }
            out.append(ReplayRecord(time: Double(t), direction: dir, payload: Data(payload)))
        }
        records = out
    }

    public init(fileURL: URL) throws {
        try self.init(data: try Data(contentsOf: fileURL))
    }

    /// 按「一组应答对应一个控制包」分组，忽略 TCP 记录，直到下一个 controlOut 边界。
    /// 返回本批应答与下一游标；末尾循环回放由调用方 rewind 控制。
    public func responseBatch(from index: Int) -> (batch: [Data], next: Int) {
        var batch: [Data] = []
        var i = index
        while i < records.count {
            let record = records[i]
            if record.direction == .responseIn {
                batch.append(record.payload)
            } else if record.direction == .controlOut, !batch.isEmpty {
                break
            }
            i += 1
        }
        return (batch, i)
    }

    public var tcpOutFrames: [Data] {
        records.filter { $0.direction == .tcpOut }.map(\.payload)
    }
}
