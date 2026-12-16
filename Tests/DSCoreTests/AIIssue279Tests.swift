import Foundation
// #279 的两组用例要读分帧器的观测钩子（internal，只在调试构建里有）：数「每一段找过多少字节」，不靠墙钟计时下结论。
// 只在调试构建里用 @testable：release 构建里 DSCore 不带 -enable-testing，@testable 会让 scripts/build-app.sh 的
// universal release 构建（连 DSCoreTests 一起编）编不过。边界那一组只用公开接口，两种构建都跑。
#if DEBUG
@testable import DSCore
#else
import DSCore
#endif

// MARK: - #279：AILineFramer.readLine 只找没找过的字节
//
// 缺陷：readLine 每一回都从缓冲区开头重新找换行符。审批等待期每 20 毫秒调一回（AIIPCHost.handleControl），
// 缓冲里压着接近单行上限的半行时，从头找一遍的时间一超过 20 毫秒，这一回就到不了读流那一步：
// 新字节读不进来，超限报不出来，对端关闭也发现不了，空转到 30 秒审批到期。
//
// 这里钉住三件事：
//   ① 每个字节只找一次，单段不超过一个读块。扫描量由调试构建里的观测钩子来数，和机器快慢无关；
//   ② 把「找一遍要花的时间」按慢机器代入之后，20 毫秒的预算下照样读得进新字节、报得出超限、看得到关闭；
//   ③ 空行、多行、半包、跨读块换行、正好到顶、越线、多次超时、关闭、硬错误、总超时，只找新字节之后行为不变。
// 全部走内存流，不占端口，不拿单次计时当结论。审批等待期在真实宿主上的那一条在 AIPhase3HostBridgeTests 里。

func runAIIssue279Tests() {
    runTest("aiIssue279LineFramerBoundaries", aiIssue279BoundaryTests)
    #if DEBUG
    runTest("aiIssue279LineFramerScansEachByteOnce", aiIssue279ScanCountTests)
    runTest("aiIssue279LineFramerShortTimeoutSlowScan", aiIssue279SlowScanTests)
    #endif
}

// MARK: 夹具

/// #279 的内存流：按喂进来的先后交出去，每次 read 最多交 chunkSize 字节（默认 65_536，与真实读块同量级）。
/// 没有数据时像真实传输一样等到这一回的超时再回 -1，所以空闲的 readLine 一回只读一次。
/// closePeer() 之后先交完剩下的字节再回 0（对端有序关闭）；fail() 之后回 -2（硬错误）。
/// 记着 read 被调了几回、一共喂进来多少字节、交出多少字节、每回要了多长的超时。
private final class AI279Stream: AILocalStream {
    private var pending: [UInt8] = []
    private var peerClosed = false
    private var broken = false
    private(set) var readCalls = 0
    private(set) var fed = 0
    private(set) var delivered = 0
    private(set) var requestedTimeouts: [Int] = []
    /// 每一回 read 最多交多少
    let chunkSize: Int

    init(chunkSize: Int = 65_536) {
        self.chunkSize = chunkSize
    }

    func feed(_ bytes: [UInt8]) {
        pending.append(contentsOf: bytes)
        fed += bytes.count
    }
    func feed(_ text: String) { feed(Array(text.utf8)) }
    func closePeer() { peerClosed = true }
    func fail() { broken = true }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, timeoutMs: Int) -> Int {
        readCalls += 1
        requestedTimeouts.append(timeoutMs)
        if broken { return -2 }
        let got = min(count, chunkSize, pending.count)
        guard got > 0 else {
            if peerClosed { return 0 }
            // 真实传输会等满超时；封顶 250 毫秒，预算要是传错了也不让用例干等
            Thread.sleep(forTimeInterval: Double(min(max(timeoutMs, 1), 250)) / 1000)
            return -1
        }
        let target = buffer.assumingMemoryBound(to: UInt8.self)
        for index in 0..<got { target[index] = pending[index] }
        pending.removeFirst(got)
        delivered += got
        return got
    }

    func write(_ data: Data, timeoutMs: Int) -> Bool { true }
    var peerDescription: String { "issue-279 in-memory stream" }
    func close() {}
}

/// 短超时下收一行：到时间的那一回接着再调，直到凑齐、被拒或断开，返回那个不是 .timedOut 的结果。
/// 分段到达的大行靠它拼完：每一次超时之前读进来的字节都留着，下一回接着收。
private func ai279Receive(_ framer: AILineFramer, timeoutMs: Int, maximumCalls: Int = 200) -> AILineFramer.Outcome {
    var outcome = framer.readLine(timeoutMs: timeoutMs)
    var calls = 1
    while case .timedOut = outcome, calls < maximumCalls {
        outcome = framer.readLine(timeoutMs: timeoutMs)
        calls += 1
    }
    return outcome
}

private func ai279Filler(_ count: Int) -> [UInt8] { [UInt8](repeating: 0x61, count: count) }

private func ai279Bytes(_ text: String) -> Data { Data(text.utf8) }

#if DEBUG
/// 给分帧器挂上计数钩子。返回的两个读取器：到现在为止一共找过多少字节、单独一段最多找过多少字节。
private func ai279TrackSearches(_ framer: AILineFramer) -> (total: () -> Int, largestPass: () -> Int) {
    var total = 0
    var largest = 0
    framer.hookAfterSearchForTest = { count in
        total += count
        largest = max(largest, count)
    }
    return (total: { total }, largestPass: { largest })
}

/// 慢机器：一段里要找的字节一多，找的时间就长。这里不依赖机器快慢，把时间直接代入——
/// 一段找过 slowPassBytes 以上就当花了 40 毫秒，比审批等待期那 20 毫秒的预算还长（#279 里 Debug 构建找 1 MiB
/// 超过 20 毫秒，是同一种情形）。只找新到的那一段时每一段都不超过一个读块，代入的时间是 0。
private func ai279SlowMachine(_ framer: AILineFramer, slowPassBytes: Int) {
    framer.hookAfterSearchForTest = { count in
        if count >= slowPassBytes { Thread.sleep(forTimeInterval: 0.04) }
    }
}
#endif

// MARK: ③ 边界（只用公开接口）

private func aiIssue279BoundaryTests() {
    let limit = AIIPC.defaultMaximumLineBytes
    var wire = AI279Stream()
    var framer = AILineFramer(stream: wire, maximumLineBytes: 1024)

    // 空行：换行符自己就是一行，交出一个空行；连着的空行一个一个交
    wire.feed("\n\n\n")
    check(framer.readLine(timeoutMs: 50) == .line(Data()), "单独一个换行符交出一个空行")
    check(framer.readLine(timeoutMs: 50) == .line(Data()), "连着的第二个空行照常交出")
    check(framer.readLine(timeoutMs: 50) == .line(Data()), "连着的第三个空行照常交出")
    check(framer.readLine(timeoutMs: 20) == .timedOut, "空行取完之后什么都不剩")

    // 一个读块里挤着好几行，末尾还带着半行：一行一行交，半行留着等后半个
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed("one\ntwo\nth")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("one")), "同一块里的第一行先交")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("two")), "第二行跟着交")
    check(framer.readLine(timeoutMs: 20) == .timedOut, "块尾的半行不当作一行，等到时间返回 .timedOut")
    wire.feed("ree\nfour\n")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("three")), "后半个到了，拼成完整的一行")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("four")), "它后面的下一行照常")
    check(framer.readLine(timeoutMs: 20) == .timedOut, "取完之后缓冲是空的")

    // 一次读进来一大把短行：之后不再读流，也一行不漏、一行不串
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed((1...300).map { "line-\($0)" }.joined(separator: "\n") + "\n")
    var mismatched: [Int] = []
    for index in 1...300 {
        guard case .line(let data) = framer.readLine(timeoutMs: 50), data == ai279Bytes("line-\(index)") else {
            mismatched.append(index)
            break
        }
    }
    check(mismatched.isEmpty, "一次读进来的 300 行逐行交出，顺序与内容都对（第 \(mismatched.first ?? 0) 行不对）")
    check(wire.readCalls == 1, "这一把只读了一回，后面的行都是从缓冲里取的（读了 \(wire.readCalls) 回）")

    // 回车换行分两个读块到：分帧只认 0x0A，回车留在行里，和它们一起到时一样
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed("a\r")
    check(framer.readLine(timeoutMs: 20) == .timedOut, "回车不是换行，这一行还没完")
    wire.feed("\n")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("a\r")), "换行符晚一个读块到，回车留在行里")

    // 正好等于上限的一行（上限取最小值 1024），分段到、换行符晚到一个读块：照常交出（#180 的规则不变）
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed(ai279Filler(300))
    check(framer.readLine(timeoutMs: 20) == .timedOut, "到 300 字节：半行，等到时间")
    wire.feed(ai279Filler(700))
    check(framer.readLine(timeoutMs: 20) == .timedOut, "到 1000 字节：还是半行")
    wire.feed(ai279Filler(24))
    check(framer.readLine(timeoutMs: 20) == .timedOut, "正好到上限：没有换行符，接着等")
    wire.feed("\n")
    check(framer.readLine(timeoutMs: 50) == .line(Data(ai279Filler(1024))), "正好等于上限的一行在换行符晚到之后交出")
    wire.feed("next\n")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("next")), "它后面的下一行照常")

    // 到顶之后再来一个字节才换行：拒（#178 的规则不变，找到换行符先比上限）；拒过之后缓冲是空的
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed(ai279Filler(1024))
    check(framer.readLine(timeoutMs: 20) == .timedOut, "正好到上限的半行先等一等")
    wire.feed("b\n")
    check(framer.readLine(timeoutMs: 50) == .tooLarge(limit: 1024), "上限上多一个字节才换行，报 .tooLarge")
    wire.feed("ok\n")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("ok")), "被拒的行不留东西，下一行照常")

    // 没有换行符、直接越过上限：拒
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed(ai279Filler(1025))
    check(framer.readLine(timeoutMs: 50) == .tooLarge(limit: 1024), "没有换行符、比上限多一个字节，报 .tooLarge")
    wire.feed("ok\n")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("ok")), "被拒之后缓冲是空的，下一行照常")

    // 多次超时之后接着收：一个字节一个字节地来，中间每一回都超时，最后拼出完整的一行，顺序不变
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    let piecewise = Array("abcdefghij".utf8)
    var premature = 0
    for byte in piecewise {
        wire.feed([byte])
        if framer.readLine(timeoutMs: 5) != .timedOut { premature += 1 }
    }
    check(premature == 0, "十回超时里没有一回把半行当成一行交出（\(premature) 回交早了）")
    wire.feed("\n")
    check(framer.readLine(timeoutMs: 50) == .line(Data(piecewise)), "换行符到了，十次超时之间攒下的字节按原顺序拼成一行")

    // 对端关闭：缓冲里有整行先交整行；后面的半行不当作一行交出；再读就是 .closed
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed("a\nb")
    wire.closePeer()
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("a")), "对端关了，缓冲里的整行照样先交出")
    check(wire.readCalls == 1, "读一回就把 a、换行符和半行一起取进缓冲，整行随即交出（读了 \(wire.readCalls) 回）")
    check(framer.readLine(timeoutMs: 50) == .closed, "剩下的半行不当作一行，读到对端关闭")
    check(wire.readCalls == 2, "半行留在缓冲里没交出，读流只为看到关闭（读了 \(wire.readCalls) 回）")
    check(framer.readLine(timeoutMs: 50) == .closed, "关闭之后再读还是 .closed")

    // 缓冲里压着正好一上限的半行时对端关闭：报 .closed，不是一直 .timedOut
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed(ai279Filler(1024))
    check(framer.readLine(timeoutMs: 20) == .timedOut, "正好到上限的半行先等一等")
    wire.closePeer()
    check(framer.readLine(timeoutMs: 50) == .closed, "压着满缓冲的半行时对端关闭，下一回就报 .closed")

    // 硬错误：半行留着的时候连接坏了
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed("half")
    check(framer.readLine(timeoutMs: 20) == .timedOut, "半行先等一等")
    wire.fail()
    check(framer.readLine(timeoutMs: 50) == .failed, "连接坏了报 .failed")

    // 总超时照旧交给流：一回调用里交给流的每一段等待都是这次剩下的预算，不超出去，也不是 0 或负数
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    wire.feed(ai279Filler(1000))
    let started = DispatchTime.now().uptimeNanoseconds
    check(framer.readLine(timeoutMs: 30) == .timedOut, "半行等到 30 毫秒的预算用完，回 .timedOut")
    let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    check(wire.requestedTimeouts.allSatisfy { $0 > 0 && $0 <= 30 },
          "交给流的等待都在 30 毫秒的预算之内（\(wire.requestedTimeouts)）")
    check(elapsedMs < 1_000, "30 毫秒的调用不会迟迟不回（\(elapsedMs) 毫秒）")

    // 默认上限（1 MiB）正好是 16 个读块。一块一块地到、每块之间只给 20 毫秒：半行一直等着，换行符晚一拍到就交出
    let block = 65_536
    func arriveBlockByBlock() -> [AILineFramer.Outcome] {
        (0..<(limit / block)).map { _ in
            wire.feed(ai279Filler(block))
            return framer.readLine(timeoutMs: 20)
        }
    }
    wire = AI279Stream()
    framer = AILineFramer(stream: wire)
    check(arriveBlockByBlock().allSatisfy { $0 == .timedOut },
          "默认上限下 16 个读块一块一块地到，每一块之后都是没凑齐的半行，等到时间")
    check(wire.delivered == limit, "16 块都进了缓冲（\(wire.delivered) 字节）")
    wire.feed("\n")
    check(framer.readLine(timeoutMs: 50) == .line(Data(ai279Filler(limit))), "换行符晚一拍到，正好到顶的一行交出")
    // 一次到齐、比上限多一个字节：拒；拒过之后缓冲是空的
    wire.feed(ai279Filler(limit + 1) + [0x0A])
    check(ai279Receive(framer, timeoutMs: 20) == .tooLarge(limit: limit), "默认上限上多一个字节，报 .tooLarge")
    check(framer.readLine(timeoutMs: 20) == .timedOut, "被拒之后缓冲是空的")
    // 又是正好到顶的半行，之后再来一个非换行字节：拒
    check(arriveBlockByBlock().allSatisfy { $0 == .timedOut }, "又是 16 块没凑齐的半行")
    wire.feed("x\n")
    check(framer.readLine(timeoutMs: 50) == .tooLarge(limit: limit), "之后再来一个非换行字节，报 .tooLarge")
}

#if DEBUG
// MARK: ① 每个字节只找一次

private func aiIssue279ScanCountTests() {
    let block = 65_536
    let limit = AIIPC.defaultMaximumLineBytes

    // Issue 的现场：审批等待期每 20 毫秒调一回，对端一块一块压进来接近上限的无换行字节，最后一块越线。
    // 修复前每一回都从缓冲区开头重找，单段就有 1 MiB，找过的字节是读进来的二十几倍
    var wire = AI279Stream()
    var framer = AILineFramer(stream: wire)
    var tracked = ai279TrackSearches(framer)
    var notTimedOut = 0
    for _ in 0..<(limit / block) {
        wire.feed(ai279Filler(block))
        if framer.readLine(timeoutMs: 20) != .timedOut { notTimedOut += 1 }
    }
    check(notTimedOut == 0, "压到上限的 16 块都没有换行符，每一回都等到时间才回 .timedOut（\(notTimedOut) 回不是）")
    check(wire.delivered == limit, "16 块都读进来了（读进来 \(wire.delivered) 字节，该是 \(limit)）")
    check(tracked.total() <= wire.delivered,
          "找过的字节不超过读进来的字节：每个字节只找一次（找了 \(tracked.total()) 字节，读进来 \(wire.delivered) 字节）")
    check(tracked.largestPass() <= block,
          "单独一段不超过一个读块：缓冲里压着多少，都不先重找一遍（单段最大 \(tracked.largestPass()) 字节，读块 \(block)）")
    // 第 17 块越线：读进来就拒
    wire.feed(ai279Filler(block))
    check(framer.readLine(timeoutMs: 20) == .tooLarge(limit: limit), "第 17 块越线，读进来就报 .tooLarge")
    check(wire.delivered == limit + block, "第 17 块读进来了（读进来 \(wire.delivered) 字节）")
    // 拒过之后扫描位置和缓冲一起归零，下一行照常
    wire.feed("ok\n")
    check(framer.readLine(timeoutMs: 50) == .line(ai279Bytes("ok")), "被拒的行之后，下一行照常交出")
    check(tracked.total() <= wire.delivered,
          "从头到尾每个字节只找一次（找了 \(tracked.total()) 字节，读进来 \(wire.delivered) 字节）")

    // 细水长流：上限 1024，一次 7 个字节，每一回之间都超时。半行越攒越长，新到的 7 个字节不该把前面的一起重找
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    tracked = ai279TrackSearches(framer)
    for _ in 0..<60 {
        wire.feed(ai279Filler(7))
        _ = framer.readLine(timeoutMs: 2)
    }
    wire.feed([0x0A])
    check(framer.readLine(timeoutMs: 50) == .line(Data(ai279Filler(420))), "60 次超时之间攒下 420 字节，凑成一行")
    check(tracked.total() <= wire.delivered,
          "半行攒了 60 回，每个字节还是只找一次（找了 \(tracked.total()) 字节，读进来 \(wire.delivered) 字节）")

    // 一次读进来一大把短行：逐行取的时候每行只找自己那一段
    wire = AI279Stream()
    framer = AILineFramer(stream: wire, maximumLineBytes: 1024)
    tracked = ai279TrackSearches(framer)
    wire.feed((1...300).map { "line-\($0)\n" }.joined())
    for _ in 1...300 { _ = framer.readLine(timeoutMs: 20) }
    check(tracked.total() <= wire.delivered,
          "300 行逐行取，每行只找自己那一段（找了 \(tracked.total()) 字节，读进来 \(wire.delivered) 字节）")
}

// MARK: ② 短超时 × 慢机器

/// 尺寸按 Issue 的现场等比缩小：上限 = 8 个读块，慢机器的门槛 = 半个上限 = 4 个读块，每回 20 毫秒。
/// 缩小是为了让真实的扫描耗时可忽略（Debug 构建里找 1 KiB 是几十微秒），结论只来自代入的时间，与机器负载无关。
private func aiIssue279SlowScanTests() {
    let block = 1_024
    let limit = 8 * block
    let slowPass = 4 * block
    func plugged() -> (stream: AI279Stream, framer: AILineFramer) {
        let stream = AI279Stream(chunkSize: block)
        let framer = AILineFramer(stream: stream, maximumLineBytes: limit)
        ai279SlowMachine(framer, slowPassBytes: slowPass)
        return (stream, framer)
    }
    /// 把流里现成的字节读进缓冲：到时间的那一回接着再调，直到流交完为止
    func buffered(_ stream: AI279Stream, _ framer: AILineFramer) {
        var calls = 0
        while stream.delivered < stream.fed, calls < 20 {
            _ = framer.readLine(timeoutMs: 20)
            calls += 1
        }
    }

    // 缓冲压到上限之后再来第 9 块：20 毫秒的预算里必须读得进来并报超限。
    // 修复前每一回光是把缓冲里的 8 块重找一遍就花了 40 毫秒，一回都到不了读流，永远是 .timedOut
    var (wire, framer) = plugged()
    for _ in 0..<(limit / block) {
        wire.feed(ai279Filler(block))
        _ = framer.readLine(timeoutMs: 20)
    }
    check(wire.delivered == limit, "8 块一块一块地压进缓冲（进了 \(wire.delivered) 字节，该是 \(limit)）")
    wire.feed(ai279Filler(block))
    let readsBefore = wire.readCalls
    let first = framer.readLine(timeoutMs: 20)
    let readsForFirst = wire.readCalls - readsBefore
    let rest = (0..<4).map { _ in framer.readLine(timeoutMs: 20) }
    check(first == .tooLarge(limit: limit), "慢机器上缓冲压到上限，第 9 块在第一回就报 .tooLarge（实际 \(first)）")
    check(readsForFirst == 1, "报超限之前读进来一块，也只读了这一块（读了 \(readsForFirst) 回）")
    check(rest.allSatisfy { $0 == .timedOut },
          "被拒的行整块丢掉，之后对端没再发东西，剩下的几回只是等到时间（\(rest)）")

    // 压着整整一上限的半行时对端关闭：下一回就看得到，不用等审批到期
    (wire, framer) = plugged()
    wire.feed(ai279Filler(limit))
    buffered(wire, framer)
    check(wire.delivered == limit, "一上限的半行进了缓冲（进了 \(wire.delivered) 字节）")
    let readsSoFar = wire.readCalls
    wire.closePeer()
    check(framer.readLine(timeoutMs: 20) == .closed, "慢机器上压着整整一上限的半行时对端关闭，下一回就报 .closed")
    check(wire.readCalls == readsSoFar + 1, "看到关闭只多读了一回（多读了 \(wire.readCalls - readsSoFar) 回）")

    // 压着整整一上限的半行时连接坏了：同理
    (wire, framer) = plugged()
    wire.feed(ai279Filler(limit))
    buffered(wire, framer)
    check(wire.delivered == limit, "一上限的半行进了缓冲（进了 \(wire.delivered) 字节）")
    wire.fail()
    check(framer.readLine(timeoutMs: 20) == .failed, "慢机器上压着整整一上限的半行时连接坏了，下一回就报 .failed")

    // 合法的大行：正好到顶，连换行符 9 个读块。慢机器上用 20 毫秒的预算收，一回就收完，读流 9 回
    (wire, framer) = plugged()
    wire.feed(ai279Filler(limit) + [0x0A])
    var calls = 0
    var outcome: AILineFramer.Outcome = .timedOut
    repeat {
        outcome = framer.readLine(timeoutMs: 20)
        calls += 1
    } while outcome == .timedOut && calls < 20
    check(outcome == .line(Data(ai279Filler(limit))),
          "慢机器上正好到顶的一行分 9 块到齐，20 毫秒的预算下收完（\(calls) 回，\(outcome)）")
    check(wire.readCalls == 9, "每一回读流都读进来一块，没有空读（读了 \(wire.readCalls) 回）")
}
#endif
