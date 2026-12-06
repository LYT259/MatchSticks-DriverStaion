import Foundation
import DSCore

// MARK: NT4 出站队列、Windows 超时换算、限频日志的单元测试
//
// PR #140 的验收指出三处小问题：出站队列在持续轻度背压下不压缩、已弹出的帧一直被引用；
// Windows 超时换算把亚毫秒入参整除成 0（永不超时），负数或超大入参会崩；限频日志用的是墙钟。
// 这里都是纯内存用例，不碰套接字、不占端口。

/// 带序号的帧：前 4 字节是大端序号，后面跟着一段由序号决定的填充。内容逐字节对得上，才算这一帧完好
private func nt4SequencedFrame(_ sequence: Int) -> Data {
    var frame = Data(count: 4 + (sequence % 7) * 16)
    let value = UInt32(truncatingIfNeeded: sequence)
    frame[0] = UInt8(value >> 24)
    frame[1] = UInt8(value >> 16)
    frame[2] = UInt8(value >> 8)
    frame[3] = UInt8(value & 0xFF)
    for index in 4..<frame.count { frame[index] = UInt8(truncatingIfNeeded: sequence &+ index &* 31) }
    return frame
}

// MARK: 出站队列在持续轻度背压下保持有界

func nt4OutboundQueueCompactionTests() {
    // 模拟 50Hz 持续发包、客户端长期积压 depth 帧不归零的工况：先压到 depth，之后每轮入一帧、出一帧
    for depth in [2, 100] {
        let rounds = 20_000
        let queue = OutboundQueue(byteLimit: 1 << 20, frameLimit: 1024)
        var nextToEnqueue = 0
        var nextToPop = 0
        var worstSlots = 0
        var worstRetained = 0
        var intact = true
        for _ in 0..<depth {
            queue.enqueue(nt4SequencedFrame(nextToEnqueue))
            nextToEnqueue += 1
        }
        for _ in 0..<rounds {
            if queue.enqueue(nt4SequencedFrame(nextToEnqueue)) != .enqueued { intact = false; break }
            nextToEnqueue += 1
            guard case let .frame(frame) = queue.next(), frame == nt4SequencedFrame(nextToPop) else {
                intact = false; break
            }
            nextToPop += 1
            worstSlots = max(worstSlots, queue.storageSlotCountForTest)
            worstRetained = max(worstRetained, queue.retainedFrameCountForTest)
        }
        // 最后留在队列里的 depth 帧也要完好，读完再关，next() 才会返回 done
        while nextToPop < nextToEnqueue {
            guard case let .frame(frame) = queue.next(), frame == nt4SequencedFrame(nextToPop) else {
                intact = false; break
            }
            nextToPop += 1
        }
        queue.close()
        var done = false
        if case .done = queue.next() { done = true }
        // 压缩规则：已弹出的槽位达到 64 个、且占到数组一半以上才搬一次，所以最多攒到 max(64, depth) + depth
        let bound = max(64, depth) + depth
        check(intact && done && nextToPop == rounds + depth,
              "NT4 队列压缩（积压 \(depth) 帧）：\(rounds) 轮入队 / 出队之后顺序与字节完好，读出 \(nextToPop) 帧")
        check(worstSlots <= bound,
              "NT4 队列压缩（积压 \(depth) 帧）：底层存储槽位数始终有界，不随操作次数增长（最多 \(worstSlots)，上限 \(bound)；共 \(rounds) 轮）")
        check(worstRetained <= depth + 1,
              "NT4 队列压缩（积压 \(depth) 帧）：弹出的帧立刻不再被引用（最多同时引用 \(worstRetained) 帧）")
    }
}

// MARK: Windows 超时换算

func nt4WindowsTimeoutMillisecondsTests() {
    let examples: [(seconds: Int, microseconds: Int, expected: UInt32)] = [
        (0, 0, 0),               // 全 0：不设超时
        (0, 1, 1),               // 正的亚毫秒：按 1 毫秒算，不能变成「永不超时」
        (0, 500, 1),
        (0, 999, 1),
        (0, 1000, 1),
        (0, 1500, 1),            // 向下取整
        (0, 200_000, 200),
        (1, 0, 1000),
        (5, 250_000, 5250),
    ]
    for example in examples {
        let actual = SocketCompat.windowsTimeoutMilliseconds(seconds: example.seconds, microseconds: example.microseconds)
        check(actual == example.expected,
              "Windows 超时换算：\(example.seconds) 秒 \(example.microseconds) 微秒 → \(example.expected) 毫秒（得到 \(actual)）")
    }
}

/// 负数入参：先把秒与微秒合起来算总时长。总时长不为正一律按 0（不设超时）处理；
/// 正负相抵之后只剩一点正时长，按 1 毫秒算
func nt4WindowsTimeoutNegativeInputTests() {
    let examples: [(seconds: Int, microseconds: Int, expected: UInt32)] = [
        (-1, 0, 0),
        (0, -500, 0),
        (1, -999_999, 1),            // 合起来只剩 1 微秒
        (1, -1_000_000, 0),          // 恰好抵消
        (1, -2_000_000, 0),
        (-3, 3_000_000, 0),
        (-3, 3_000_500, 1),          // 合起来只剩 500 微秒
        (-3, 4_000_500, 1000),       // 合起来是 1.0005 秒
        (5, -4_999_000, 1),
    ]
    for example in examples {
        let actual = SocketCompat.windowsTimeoutMilliseconds(seconds: example.seconds, microseconds: example.microseconds)
        check(actual == example.expected,
              "Windows 超时换算（负数）：\(example.seconds) 秒 \(example.microseconds) 微秒 → \(example.expected) 毫秒（得到 \(actual)）")
    }
}

/// 超大入参：秒数乘一百万会溢出，换算过程不能崩；结果超出 UInt32 能表示的范围时饱和到上限
func nt4WindowsTimeoutHugeInputTests() {
    let examples: [(seconds: Int, microseconds: Int, expected: UInt32)] = [
        (4_294_967, 295_000, UInt32.max),   // 恰好等于 UInt32.max 毫秒
        (4_294_967, 296_000, UInt32.max),   // 刚好超出 1 毫秒
        (Int.max, 0, UInt32.max),
        (Int.max, Int.max, UInt32.max),
        (Int.max, Int.min, UInt32.max),
        (0, Int.max, UInt32.max),
    ]
    for example in examples {
        let actual = SocketCompat.windowsTimeoutMilliseconds(seconds: example.seconds, microseconds: example.microseconds)
        check(actual == example.expected,
              "Windows 超时换算（超大）：\(example.seconds) 秒 \(example.microseconds) 微秒 → \(example.expected) 毫秒（得到 \(actual)）")
    }
}

/// 最小值：乘一百万同样溢出，只是方向为负，按 0 处理
func nt4WindowsTimeoutMinimumInputTests() {
    let examples: [(seconds: Int, microseconds: Int, expected: UInt32)] = [
        (Int.min, 0, 0),
        (Int.min, Int.min, 0),
        (Int.min, Int.max, 0),
    ]
    for example in examples {
        let actual = SocketCompat.windowsTimeoutMilliseconds(seconds: example.seconds, microseconds: example.microseconds)
        check(actual == example.expected,
              "Windows 超时换算（最小值）：\(example.seconds) 秒 \(example.microseconds) 微秒 → \(example.expected) 毫秒（得到 \(actual)）")
    }
}

// MARK: 限频日志

/// 测试里手动拨的时钟：只往前拨，站在单调时钟的位置上
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 500

    func read() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return now
    }

    func advance(by seconds: TimeInterval) {
        lock.lock(); now += seconds; lock.unlock()
    }
}

func nt4RateLimitedLogTests() {
    let clock = ManualClock()
    let log = RateLimitedLog(window: 10, clock: { clock.read() })
    var lines: [String] = []
    for index in 0..<4 {
        if let line = log.line({ "连接掉线 \(index)" }) { lines.append(line) }
    }
    check(lines == ["连接掉线 0"], "限频日志：窗口里连来 4 条只放行第一条（得到 \(lines.count) 条）")

    // 快到窗口边但还差一点：仍然抑制，压掉的条数继续累加
    clock.advance(by: 9.9)
    if let line = log.line({ "连接掉线 4" }) { lines.append(line) }
    check(lines.count == 1, "限频日志：离上一条还不到一个窗口时仍然抑制")

    // 跨过窗口：这一条放行，末尾带上窗口里压掉的条数（前 3 条加刚才那 1 条）
    clock.advance(by: 0.2)
    var crossed: String?
    if let line = log.line({ "连接掉线 5" }) { crossed = line }
    check(crossed == "连接掉线 5" + tr("（本窗口另抑制 %d 条同类日志）", 4),
          "限频日志：过了窗口的那一条带上窗口里压掉的条数（得到 \(crossed ?? "nil")）")

    // 压掉的条数已经清掉：再过一个窗口，下一条就是干干净净的一行
    clock.advance(by: 10.5)   // 明确越过窗口；正好落在边上会被浮点误差卡在窗口里
    var fresh: String?
    if let line = log.line({ "连接掉线 6" }) { fresh = line }
    check(fresh == "连接掉线 6", "限频日志：压掉的条数只在跨窗口那一行上带一次（得到 \(fresh ?? "nil")）")

    // 不注入时钟时的默认时钟：开机以来的秒数，只增不减，跟墙钟无关
    let earlier = RateLimitedLog.monotonicClock()
    Thread.sleep(forTimeInterval: 0.02)
    let later = RateLimitedLog.monotonicClock()
    check(later - earlier >= 0.01 && abs(later - Date().timeIntervalSince1970) > 86_400,
          "限频日志：默认时钟是单调的开机时长，不是墙钟（间隔 \(later - earlier) 秒）")
}
