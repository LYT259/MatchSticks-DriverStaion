import Foundation
#if DEBUG
@testable import DSCore
#if canImport(Darwin)
import Darwin
#endif

func runAIIssue271Tests() {
    runTest("aiIssue271RunStepThreadQos", aiIssue271RunStepThreadQosTests)
}

private func ai271Call(_ client: AIIPCClient, _ method: String, _ params: AIJSON = [:]) -> AIJSON {
    (try? client.call(method, params: params)) ?? [:]
}

/// 这条线程此刻的优先级：Foundation 那份属性，以及 Apple 平台上内核实际给的 QoS 类。
/// 两者不一定一致：线程跑起来之后才改属性，属性写了、内核那份没变（#271）。
private struct AI271ThreadPriority: Hashable {
    var foundation: Int
    /// qos_class_self()。非 Apple 平台没有这个概念，记 nil
    var kernel: Int?
}

private func ai271CurrentThreadPriority() -> AI271ThreadPriority {
    var kernel: Int?
    #if canImport(Darwin)
    kernel = Int(qos_class_self().rawValue)
    #endif
    return AI271ThreadPriority(foundation: Thread.current.qualityOfService.rawValue, kernel: kernel)
}

private func ai271Describe(_ priority: AI271ThreadPriority) -> String {
    "foundation \(priority.foundation)，kernel \(priority.kernel.map(String.init) ?? "无")"
}

private final class AI271List: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [AI271ThreadPriority] = []
    func append(_ entry: AI271ThreadPriority) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }
    var all: [AI271ThreadPriority] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

/// 一条不设优先级的线程读到的值。对照用：说明这套读数不是恒为 userInteractive。
private func ai271UntouchedThreadPriority() -> AI271ThreadPriority {
    let seen = AI271List()
    let thread = Thread { seen.append(ai271CurrentThreadPriority()) }
    thread.start()
    let deadline = Date(timeIntervalSinceNow: 2)
    while seen.all.isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
    return seen.all.first ?? AI271ThreadPriority(foundation: Int.min, kernel: nil)
}

/// 受控时钟：读一次走 1µs（当作这一拍的活儿），睡多久走多久；每次读钟都记下所在线程的优先级。
/// 试验在引擎线程上一口气跑完、不真睡，这个套件与机器负载无关。
private final class AI271ObservedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000
    let priorities = AI271List()

    var clock: AIRunStepEngine.Clock {
        .init(now: { self.read() }, sleep: { self.advance($0) })
    }

    private func read() -> UInt64 {
        priorities.append(ai271CurrentThreadPriority())
        lock.lock()
        defer { lock.unlock() }
        nanos += 1_000
        return nanos
    }

    private func advance(_ seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        nanos += UInt64(seconds * 1_000_000_000)
    }
}

/// 用受控时钟在引擎上直接跑一次 run-step（不经过 IPC），等到最后一帧。
private func ai271ObservedRun(_ rig: AIPhase2Rig, _ clock: AI271ObservedClock, round: Int) -> AIJSON {
    var request = AIRunStepRequest(duration: 0.3)
    request.settleTicks = 0
    request.topics = ["/Tuning/measurement"]
    let engine = AIRunStepEngine(plane: rig.host.plane, session: "issue-271-\(round)", request: request, clock: clock.clock)
    do {
        try engine.launch()
    } catch {
        check(false, "第 \(round) 轮能起来（\(error)）")
        return [:]
    }
    defer { engine.abort() }
    var last: AIJSON = [:]
    let deadline = Date(timeIntervalSinceNow: 20)
    while Date() < deadline {
        // 收尾已经开始、最后一帧还没入队的那一小段里 nextFrame 回 nil，回 nil 不算结束
        guard let frame = engine.nextFrame(timeoutMs: 1_000) else {
            Thread.sleep(forTimeInterval: 0.001)
            continue
        }
        last = frame.result
        if frame.final { return last }
    }
    check(false, "第 \(round) 轮交出了最后一帧（\(last)）")
    return last
}

/// run-step 的节拍线程要真的跑在 userInteractive 上（#271）。优先级得在启动前设：线程跑起来之后再改，
/// Apple 平台上 Foundation 的属性写了、内核给的还是默认档。Linux 与 Windows 上这个属性只是存取、没有调度效果，
/// 那两端这条用例钉住的是「没有把它整个删掉」。读数一律拿符号比，两边的原始值不一样。
private func aiIssue271RunStepThreadQosTests() {
    let userInteractive = QualityOfService.userInteractive.rawValue
    let untouched = ai271UntouchedThreadPriority()
    check(untouched.foundation != userInteractive, "不设优先级的线程读到的不是 userInteractive（\(ai271Describe(untouched))）")
    #if canImport(Darwin)
    check(untouched.kernel == Int(QOS_CLASS_DEFAULT.rawValue), "内核给不设优先级的线程的是默认档（\(ai271Describe(untouched))）")
    #endif

    guard let rig = try? AIPhase2Rig(label: "issue-271-qos") else {
        check(false, "能建起 run-step 线程优先级的测试环境")
        return
    }
    defer { rig.cleanup() }
    try? rig.host.start()
    _ = ai271Call(rig.client(), "sim.start")

    // 每次试验都是一条新线程，连跑三轮
    for round in 0..<3 {
        let clock = AI271ObservedClock()
        let final = ai271ObservedRun(rig, clock, round: round)
        let seen = clock.priorities.all
        let distinct = Set(seen).map(ai271Describe).sorted().joined(separator: "；")
        check(final["status"].stringValue == "completed", "第 \(round) 轮跑到时长后正常结束（实际 \(final["status"])）")
        check(!seen.isEmpty, "第 \(round) 轮在引擎线程上读过钟")
        check(seen.allSatisfy { $0.foundation == userInteractive },
              "第 \(round) 轮引擎线程从头到尾的 qualityOfService 都是 userInteractive（见到 \(distinct)）")
        #if canImport(Darwin)
        check(seen.allSatisfy { $0.kernel == Int(QOS_CLASS_USER_INTERACTIVE.rawValue) },
              "第 \(round) 轮内核从头到尾把引擎线程排在 userInteractive（见到 \(distinct)）")
        #endif
    }
    check(!rig.host.plane.isRobotEnabled && rig.host.plane.statusJSON["control"]["runStepActive"].boolValue == false,
          "这几轮都已失能、试验位已放开")
}
#endif
