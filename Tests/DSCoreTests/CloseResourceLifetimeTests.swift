import Foundation
#if DEBUG
@testable import DSCore
#else
import DSCore
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif

private final class CloseResourceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

private final class CloseResourceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var closeCount = 0
    private var interruptCount = 0
    private var finishedCount = 0

    let closeEntered = DispatchSemaphore(value: 0)
    let closeMayFinish = DispatchSemaphore(value: 0)

    var closes: Int { lock.lock(); defer { lock.unlock() }; return closeCount }
    var interrupts: Int { lock.lock(); defer { lock.unlock() }; return interruptCount }
    var finished: Int { lock.lock(); defer { lock.unlock() }; return finishedCount }

    func interrupt(_ fd: Int32) {
        lock.lock(); interruptCount += 1; lock.unlock()
    }

    func releaseAfterGate(_ fd: Int32) {
        lock.lock(); closeCount += 1; lock.unlock()
        closeEntered.signal()
        _ = closeMayFinish.wait(timeout: .now() + .seconds(10))
        SocketCompat.closeSocket(fd)
        lock.lock(); finishedCount += 1; lock.unlock()
    }

    func releaseNow(_ fd: Int32) {
        lock.lock(); closeCount += 1; lock.unlock()
        SocketCompat.closeSocket(fd)
        lock.lock(); finishedCount += 1; lock.unlock()
    }
}

private func closeResourceJoin(_ thread: Thread, limit: TimeInterval = 5) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while Date() < deadline && !thread.isFinished { Thread.sleep(forTimeInterval: 0.002) }
    return thread.isFinished
}

private func closeResourceAsync(_ returned: CloseResourceFlag, name: String, body: @escaping () -> Void) -> Thread {
    let thread = Thread {
        body()
        returned.set()
    }
    thread.name = name
    thread.start()
    return thread
}

private func closeResourceListener(port: UInt16) -> (fd: Int32, port: UInt16, error: Int32?) {
    let fd = SocketCompat.tcpSocket()
    guard fd >= 0 else { return (fd, port, SocketCompat.lastError) }
    var address = SocketCompat.loopbackAddress(port: port)
    guard SocketCompat.bindSocket(fd, &address) == 0, SocketCompat.listenSocket(fd, backlog: 1) == 0,
          let named = SocketCompat.localAddress(fd) else {
        let error = SocketCompat.lastError
        SocketCompat.closeSocket(fd)
        return (-1, port, error)
    }
    return (fd, SocketCompat.port(of: named), nil)
}

#if DEBUG
private func closeResourceParkMatchRoom(_ owner: MatchRoomSocketOwner, entered: DispatchSemaphore,
                                        gate: DispatchSemaphore) -> Thread {
    closeResourceAsync(CloseResourceFlag(), name: "matchsticks.tests.room-close-parked") {
        _ = owner.withSocket { _ in
            entered.signal()
            _ = gate.wait(timeout: .now() + .seconds(10))
        }
    }
}

private func closeResourceParkAI(_ owner: AICloseOnce<Int32>, entered: DispatchSemaphore,
                                 gate: DispatchSemaphore) -> Thread {
    closeResourceAsync(CloseResourceFlag(), name: "matchsticks.tests.ai-close-parked") {
        _ = owner.withHandle { _ in
            entered.signal()
            _ = gate.wait(timeout: .now() + .seconds(10))
        }
    }
}

func matchRoomSocketOwnerReleaseTests() {
    let listener = closeResourceListener(port: 0)
    guard listener.fd >= 0, listener.error == nil else {
        check(false, "MatchRoomSocketOwner #329: an ephemeral loopback listener starts")
        return
    }
    let probe = CloseResourceProbe()
    let owner = MatchRoomSocketOwner(listener.fd, release: probe.releaseAfterGate)
    let callEntered = DispatchSemaphore(value: 0)
    let callGate = DispatchSemaphore(value: 0)
    let caller = closeResourceParkMatchRoom(owner, entered: callEntered, gate: callGate)
    let outcomes = (0..<4).map { _ in CloseResourceFlag() }
    var stoppers: [Thread] = []
    defer {
        callGate.signal()
        probe.closeMayFinish.signal()
        _ = closeResourceJoin(caller)
        stoppers.forEach { _ = closeResourceJoin($0) }
    }
    check(callEntered.wait(timeout: .now() + .seconds(5)) == .success,
          "MatchRoomSocketOwner #329: one socket call is parked")
    stoppers = outcomes.map { outcome in
        closeResourceAsync(outcome, name: "matchsticks.tests.room-close-retire") { owner.retireAfterShutdown() }
    }
    Thread.sleep(forTimeInterval: 0.05)
    check(outcomes.allSatisfy { !$0.isSet } && owner.isRetired && !owner.isReleased,
          "MatchRoomSocketOwner #329: all waiting closes stay blocked while a call is in flight")
    callGate.signal()
    check(probe.closeEntered.wait(timeout: .now() + .seconds(5)) == .success,
          "MatchRoomSocketOwner #329: the last returning call claims close")
    Thread.sleep(forTimeInterval: 0.05)
    let returnedBeforeClose = outcomes.contains { $0.isSet }
    check(!returnedBeforeClose && !owner.isReleased && probe.closes == 1 && probe.finished == 0,
          "MatchRoomSocketOwner #329: no waiting close returns or reports release before close finishes")
    if returnedBeforeClose {
        let early = closeResourceListener(port: listener.port)
        check(early.error == nil,
              "MatchRoomSocketOwner #329: an early return would permit immediate rebind (errno \(early.error ?? -1))")
        if early.fd >= 0 { SocketCompat.closeSocket(early.fd) }
    }
    probe.closeMayFinish.signal()
    check(closeResourceJoin(caller) && stoppers.allSatisfy { closeResourceJoin($0) }
          && outcomes.allSatisfy { $0.isSet } && owner.isReleased && probe.finished == 1,
          "MatchRoomSocketOwner #329: close finishes once, then every waiting close returns released")

    let rebound = closeResourceListener(port: listener.port)
    check(rebound.fd >= 0 && rebound.error == nil,
          "MatchRoomSocketOwner #329: the same loopback port rebinds immediately after the waiting close returns")
    owner.retire()
    owner.retireAfterShutdown()
    owner.retireWithoutWaiting()
    check(owner.withSocket { _ in 1 } == nil && probe.closes == 1,
          "MatchRoomSocketOwner #329: repeated stops neither run calls nor close a reused descriptor")
    #if !os(Windows)
    if rebound.fd >= 0 {
        check(fcntl(rebound.fd, F_GETFD) >= 0,
              "MatchRoomSocketOwner #329: repeated stops leave the rebound descriptor open")
    }
    #endif
    if rebound.fd >= 0 { SocketCompat.closeSocket(rebound.fd) }
}

func aiCloseOnceReleaseTests() {
    let fd = SocketCompat.udpSocket()
    guard fd >= 0 else {
        check(false, "AICloseOnce #329: the socket fixture starts")
        return
    }
    let probe = CloseResourceProbe()
    let owner = AICloseOnce(fd, interrupt: probe.interrupt, release: probe.releaseAfterGate)
    let callEntered = DispatchSemaphore(value: 0)
    let callGate = DispatchSemaphore(value: 0)
    let caller = closeResourceParkAI(owner, entered: callEntered, gate: callGate)
    let outcomes = (0..<4).map { _ in CloseResourceFlag() }
    var stoppers: [Thread] = []
    defer {
        callGate.signal()
        probe.closeMayFinish.signal()
        _ = closeResourceJoin(caller)
        stoppers.forEach { _ = closeResourceJoin($0) }
    }
    check(callEntered.wait(timeout: .now() + .seconds(5)) == .success,
          "AICloseOnce #329: one handle call is parked")
    stoppers = outcomes.map { outcome in
        closeResourceAsync(outcome, name: "matchsticks.tests.ai-close-retire") { owner.retireInterrupting() }
    }
    Thread.sleep(forTimeInterval: 0.05)
    check(outcomes.allSatisfy { !$0.isSet } && owner.isClosed && probe.interrupts == 1 && probe.closes == 0,
          "AICloseOnce #329: concurrent waiting closes all wait and interrupt only once")
    callGate.signal()
    check(probe.closeEntered.wait(timeout: .now() + .seconds(5)) == .success,
          "AICloseOnce #329: the last returning call claims release")
    Thread.sleep(forTimeInterval: 0.05)
    check(outcomes.allSatisfy { !$0.isSet } && probe.closes == 1 && probe.finished == 0 && probe.interrupts == 1,
          "AICloseOnce #329: no close returns while release is blocked, and none interrupts the claimed handle")
    probe.closeMayFinish.signal()
    check(closeResourceJoin(caller) && stoppers.allSatisfy { closeResourceJoin($0) }
          && outcomes.allSatisfy { $0.isSet } && probe.finished == 1,
          "AICloseOnce #329: release finishes once, then every waiting close returns")
    owner.retire()
    owner.retireInterrupting()
    check(owner.withHandle { _ in 1 } == nil && probe.closes == 1 && probe.interrupts == 1,
          "AICloseOnce #329: normal repeated exit performs no more handle operations")
}
#endif

func closeResourceImmediateRebindTests() {
    var port: UInt16 = 0
    var allReleased = true
    for _ in 0..<8 {
        let listener = closeResourceListener(port: port)
        guard listener.fd >= 0, listener.error == nil else {
            check(false, "close resource integration: a loopback listener binds immediately after the prior stop")
            return
        }
        port = listener.port
        let owner = MatchRoomSocketOwner(listener.fd)
        owner.retireAfterShutdown()
        allReleased = owner.isReleased && allReleased
        #if !os(Windows)
        allReleased = fcntl(listener.fd, F_GETFD) < 0 && allReleased
        #endif
    }
    check(allReleased, "close resource integration: eight normal exits release before each immediate same-port rebind")
}
