import Foundation
import DSCore

private let tcpTestMemberID = MatchRoomMemberID(rawValue: 2)

private final class TCPTestPathClassifier {
    private let lock = NSLock()
    private var kinds: [MatchRoomMultilinkPath.Kind]
    init(_ kinds: [MatchRoomMultilinkPath.Kind]) { self.kinds = kinds }
    func classify(_ interface: MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind? {
        lock.lock()
        defer { lock.unlock() }
        return kinds.isEmpty ? nil : kinds.removeFirst()
    }
}

private func tcpTestMembership(_ id: UInt32) -> MatchRoomMultilinkProtocol.MembershipID {
    .init(uuidString: String(format: "30000000-0000-4000-8000-%012x", id))!
}

private func tcpTestTimings() -> MatchRoomMultilinkAggregator.Timings {
    // 仿真参数：只用于本机回环，不是三路生产期限。
    .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8, stateConfirmationTimeout: 0.5)
}

private func tcpTestHost() -> MatchRoomMultilinkHostAdapter {
    MatchRoomMultilinkHostAdapter(roomID: MatchRoomID(rawValue: 0x1234_5678),
                                  roomCode: MatchRoomCode("000123")!, localMembershipID: tcpTestMembership(1),
                                  timings: tcpTestTimings(),
                                  queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8)
}

private func tcpTestMember() -> MatchRoomMultilinkMemberAdapter {
    MatchRoomMultilinkMemberAdapter(roomCode: MatchRoomCode("000123")!, displayName: "Member",
                                    localMembershipID: tcpTestMembership(2), timings: tcpTestTimings(),
                                    queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8)
}

private func tcpTestAttach(_ member: MatchRoomMultilinkMemberAdapter,
                           endpoint: MatchRoomTransportEndpoint,
                           kind: MatchRoomMultilinkPath.Kind,
                           instance: UInt64) -> MatchRoomTCPMultilinkConnection {
    let connection = try! MatchRoomTCPMultilinkConnection.connect(endpoint: endpoint, binding: .loopback)
    member.attach(connection, kind: kind, instanceID: instance, at: MatchRoomSystemClock().now())
    connection.start()
    return connection
}

private func tcpTestAttachIfPossible(_ member: MatchRoomMultilinkMemberAdapter,
                                     endpoint: MatchRoomTransportEndpoint,
                                     kind: MatchRoomMultilinkPath.Kind,
                                     instance: UInt64) -> MatchRoomTCPMultilinkConnection? {
    guard let connection = try? MatchRoomTCPMultilinkConnection.connect(endpoint: endpoint, binding: .loopback) else {
        return nil
    }
    member.attach(connection, kind: kind, instanceID: instance, at: MatchRoomSystemClock().now())
    connection.start()
    return connection
}

private func tcpTestReadyMatch(_ host: MatchRoomMultilinkHostAdapter,
                               _ member: MatchRoomMultilinkMemberAdapter) -> MatchRoomMultilinkProtocol.State {
    let now = MatchRoomSystemClock().now()
    let memberStation = host.confirmedState!.assigning(tcpTestMemberID, to: .red2)!
    check(host.update(memberStation, kind: .station, at: now), "P3 TCP member station")
    check(roomWireWait(2) { member.localSnapshot?.station == .red2 }, "P3 TCP member receives station")
    let hostStation = memberStation.assigning(.host, to: .red1)!
    check(host.update(hostStation, kind: .station, at: now), "P3 TCP host station")
    check(member.send(.ready, body: .readyRequest(true), at: now), "P3 TCP member Ready request")
    check(roomWireWait(2) { host.confirmedState?.readyMembers.contains(tcpTestMemberID) == true },
          "P3 TCP host records member Ready")
    let ready = host.confirmedState!.settingReady(true, for: .host)!
    check(host.update(ready, kind: .ready, at: now), "P3 TCP host Ready")
    check(roomWireWait(2) { member.confirmedState?.readyMembers.contains(.host) == true },
          "P3 TCP member receives host Ready")
    check(host.acknowledgeLocalReady() && member.acknowledgeLocalReady(), "P3 TCP explicit Ready acknowledgement")
    return MatchRoomMultilinkProtocol.State(revision: ready.revision + 1,
        matchID: MatchRoomMatchID(rawValue: 1), assignments: ready.assignments,
        participants: [.host, tcpTestMemberID], phase: .auto).sealed()!
}

func matchRoomMultilinkTCPVersionIsolationTests() {
    let legacy = roomWireHost()
    let multilink = tcpTestHost()
    let classifier = TCPTestPathClassifier([.ethernet])
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0,
                                                legacy: legacy, multilink: multilink,
                                                pathClassifier: classifier.classify)
    let endpoint = try! server.start()
    _ = legacy.createRoom(name: "Legacy")
    let legacyCode = legacy.roomCode!
    let legacyClient = roomWireClient(endpoint: endpoint, seed: 0xFACE)
    try! legacyClient.start()
    legacyClient.join(code: legacyCode, name: "Legacy Member")
    let member = tcpTestMember()
    let connection = tcpTestAttach(member, endpoint: endpoint, kind: .ethernet, instance: 1)
    check(roomWireWait(6) { legacyClient.memberID != nil && member.localMemberID == tcpTestMemberID },
          "P3 one TCP entry accepts independent v1 and v2 rooms without downgrading either protocol")
    check(member.localSnapshot?.station == nil && member.localSnapshot?.isReady == false
          && multilink.pathSnapshots(for: tcpTestMemberID).count == 1,
          "P3 TCP v2 first join preserves unassigned and not Ready semantics")
    member.stop()
    connection.stopAndWait()
    _ = legacyClient.stop()
    multilink.stop()
    server.stop()
    check(roomWireWait(4) { connection.resources.isIdle && server.resources.isIdle },
          "P3 versioned TCP listener and both protocol clients release resources")
}

func matchRoomMultilinkTCPLinkLossRejoinTests() {
    runTCPLinkLossRejoinScenario(firstKind: .ethernet)
    runTCPLinkLossRejoinScenario(firstKind: .wifi)
}

private func runTCPLinkLossRejoinScenario(firstKind: MatchRoomMultilinkPath.Kind) {
    let secondKind: MatchRoomMultilinkPath.Kind = firstKind == .ethernet ? .wifi : .ethernet
    let host = tcpTestHost()
    let member = tcpTestMember()
    // 与下面「先接哪条」一致的期望分类顺序；因果屏障保证消费顺序严格等于这个数组
    let kinds: [MatchRoomMultilinkPath.Kind] = firstKind == .ethernet
        ? [.ethernet, .wifi, .ethernet] : [.wifi, .ethernet, .ethernet]
    let classifier = TCPTestPathClassifier(kinds)
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, multilink: host,
                                                pathClassifier: classifier.classify)
    let endpoint = try! server.start()
    let first = tcpTestAttach(member, endpoint: endpoint, kind: firstKind, instance: 1)
    // #638：pathClassifier 在每条连接独立的 RoomVersionGate 线程里并发调用；回环上入参接口相同，
    // FIFO 分类器只能保证出队顺序等于调用先后。必须先等第一条已按 firstKind 分类并关联（FIFO 首项已被它消费），
    // 再发起第二条连接，消除「host 的 .wifi 绑到客户端 ethernet socket」的分类顺序竞态。
    let firstClassified = roomWireWait(6) {
        host.pathSnapshots(for: tcpTestMemberID).contains {
            $0.link.kind == firstKind && $0.state == .available
        }
    }
    check(firstClassified,
          "P3 first TCP path classified and associated before second connects (first=\(firstKind), hostPaths=\(host.pathSnapshots(for: tcpTestMemberID)))")
    let second = tcpTestAttach(member, endpoint: endpoint, kind: secondKind, instance: 1)
    let ethernet = firstKind == .ethernet ? first : second
    let wifi = firstKind == .wifi ? first : second
    check(roomWireWait(6) {
        let paths = host.pathSnapshots(for: tcpTestMemberID)
        return member.localMemberID == tcpTestMemberID
            && paths.filter { $0.state == .available }.count == 2
            && paths.contains { $0.link.kind == .ethernet && $0.state == .available }
            && paths.contains { $0.link.kind == .wifi && $0.state == .available }
    }, "P3 two real TCP paths are simultaneously associated (first=\(firstKind), hostPaths=\(host.pathSnapshots(for: tcpTestMemberID)))")
    let match = tcpTestReadyMatch(host, member)
    check(host.update(match, kind: .matchStart, at: MatchRoomSystemClock().now())
          && roomWireWait(2) { member.localSnapshot?.participatingMatchID == match.matchID },
          "P3 TCP match reaches the member")
    wifi.close()
    // 事件驱动链路：wifi.close() 在返回前已 shutdown(SHUT_RDWR)，host 读线程 poll 一醒即 removeLink 置 .down（0 次 poll tick），
    // 2s 上界保持原值；同时核对 host 侧 Ethernet 链路仍 .available 与 member 比赛未丢（#638）
    check(roomWireWait(2) {
        let paths = host.pathSnapshots(for: tcpTestMemberID)
        return paths.contains { $0.link.kind == .wifi && $0.state == .down }
            && paths.contains { $0.link.kind == .ethernet && $0.state == .available }
    }, "P3 real Wi-Fi socket closes independently (first=\(firstKind), hostPaths=\(host.pathSnapshots(for: tcpTestMemberID)), memberPaths=\(member.pathSnapshots()))")
    check(member.localSnapshot?.participatingMatchID == match.matchID,
          "P3 one real socket loss preserves the session over the other path")
    ethernet.close()
    check(roomWireWait(2) { member.localSnapshot?.participatingMatchID == nil
          && member.localSnapshot?.isReady == false },
          "P3 loss of all real sockets aborts and clears Ready")
    let rejoined = tcpTestAttach(member, endpoint: endpoint, kind: .ethernet, instance: 2)
    check(roomWireWait(6) { member.localSnapshot?.attachmentID == 2
          && member.localSnapshot?.station == .red2 && member.localSnapshot?.isReady == false
          && member.localSnapshot?.participatingMatchID == nil },
          "P3 real rejoin preserves identity and station without restoring Ready or the old match")
    member.stop()
    for connection in [ethernet, wifi, rejoined] { connection.stopAndWait() }
    host.stop()
    server.stop()
    check(roomWireWait(4) { server.resources.isIdle }, "P3 multilink TCP server stops all paths and threads")
}

func matchRoomMultilinkTCPFailedStartReleasesListenerTests() {
    let before = roomWireOpenDescriptors()
    let configuration = MatchRoomHostTransport.Configuration(binding: .loopback, port: 0, tickInterval: 0)
    let legacy = MatchRoomHostTransport(configuration: configuration)
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, legacy: legacy)
    check((try? server.start()) == nil, "P3 invalid legacy timing fails shared listener startup")
    let after = roomWireOpenDescriptors()
    check(server.resources.isIdle && (before == nil || after == before),
          "P3 failed shared listener startup releases the real descriptor")
    server.stop()
}

func matchRoomMultilinkTCPConnectionTableTests() {
    let host = tcpTestHost()
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, multilink: host,
                                                pathClassifier: { _ in .ethernet })
    let endpoint = try! server.start()
    var successfulRounds = 0
    for index in 0..<25 {
        let member = tcpTestMember()
        guard let connection = tcpTestAttachIfPossible(member, endpoint: endpoint, kind: .ethernet,
                                                       instance: UInt64(index + 1)),
              roomWireWait(2, until: { member.localMemberID == tcpTestMemberID }) else {
            break
        }
        successfulRounds += 1
        host.removePeer(tcpTestMemberID)
        member.stop()
        connection.stopAndWait()
    }
    check(successfulRounds == 25,
          "P3 server-driven close removes the active entry so 25 successive joins still work")
    host.stop()
    server.stop()
}

func matchRoomMultilinkTCPSharedLegacyStopTests() {
    let legacy = roomWireHost()
    let host = tcpTestHost()
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0,
                                                legacy: legacy, multilink: host,
                                                pathClassifier: { _ in .ethernet })
    let endpoint = try! server.start()
    _ = legacy.stop()
    let member = tcpTestMember()
    guard let connection = tcpTestAttachIfPossible(member, endpoint: endpoint, kind: .ethernet, instance: 1) else {
        check(false, "P3 stopping v1 does not close the shared v2 listener")
        server.stop()
        return
    }
    check(roomWireWait(3) { member.localMemberID == tcpTestMemberID },
          "P3 stopping v1 does not close the shared v2 listener")
    member.stop()
    connection.stopAndWait()
    host.stop()
    server.stop()
}

func matchRoomMultilinkTCPStopRaceTests() {
    // 1. 并发放行竞态（原有用例）
    do {
        let host = tcpTestHost()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let stopped = DispatchGroup()
        let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, multilink: host,
            pathClassifier: { _ in
                entered.signal()
                _ = release.wait(timeout: .now() + 2)
                return .ethernet
            })
        let endpoint = try! server.start()
        let member = tcpTestMember()
        guard let connection = tcpTestAttachIfPossible(member, endpoint: endpoint, kind: .ethernet, instance: 1) else {
            check(false, "P3 stop-race connection fixture")
            server.stop()
            return
        }
        _ = entered.wait(timeout: .now() + 2)
        stopped.enter()
        DispatchQueue.global().async {
            server.stop()
            stopped.leave()
        }
        release.signal()
        _ = stopped.wait(timeout: .now() + 4)
        member.stop()
        connection.stopAndWait()
        check(server.resources.isIdle && host.pathSnapshots(for: tcpTestMemberID).filter {
            $0.state == .available
        }.isEmpty && host.activeConnectionCount == 0, "P3 a version-gate handoff cannot resurrect a connection after server stop")
    }

    // 2. 确定性复现 stop()-first 顺序（#717）：RoomVersionGate 停在 pathClassifier 内，
    // 等 stop() 已经完成停机（host.isStopped && boundEndpoint == nil）并进入 threads.waitAll 后再放行，
    // 修复前必触发 3 秒锁与 join 死锁且退出后 server.resources.isIdle 为假；修复后必须迅速收敛且零残留。
    do {
        let host = tcpTestHost()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let stopped = DispatchGroup()
        let timingLock = NSLock()
        var stopDuration: TimeInterval = .infinity
        let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, multilink: host,
            pathClassifier: { _ in
                entered.signal()
                _ = release.wait(timeout: .now() + 4)
                return .ethernet
            })
        let endpoint = try! server.start()
        let member = tcpTestMember()
        guard let connection = tcpTestAttachIfPossible(member, endpoint: endpoint, kind: .ethernet, instance: 1) else {
            check(false, "P3 stop-first deadlock regression connection fixture")
            server.stop()
            return
        }
        check(entered.wait(timeout: .now() + 3) == .success, "P3 stop-first fixture reaches pathClassifier")
        stopped.enter()
        DispatchQueue.global().async {
            let startedAt = Date()
            server.stop()
            let elapsed = Date().timeIntervalSince(startedAt)
            timingLock.lock()
            stopDuration = elapsed
            timingLock.unlock()
            stopped.leave()
        }
        // 等到 stop() 已进入关停段并调用了 multilink.stop()，再留短暂窗口确保其已进入 threads.waitAll
        check(roomWireWait(2) { host.isStopped && server.boundEndpoint == nil },
              "P3 stop-first fixture reaches stop() teardown before pathClassifier returns")
        Thread.sleep(forTimeInterval: 0.03)
        release.signal()
        check(stopped.wait(timeout: .now() + 2) == .success,
              "P3 stop() must complete promptly without a 3s handoff-vs-join deadlock (#717)")
        timingLock.lock()
        let elapsed = stopDuration
        timingLock.unlock()
        member.stop()
        connection.stopAndWait()
        check(elapsed < 1.5,
              "P3 stop() duration under stop-first race must stay well below the 3s deadlock timeout (got \(String(format: "%.3f", elapsed))s)")
        check(server.resources.isIdle && host.pathSnapshots(for: tcpTestMemberID).filter {
            $0.state == .available
        }.isEmpty && host.activeConnectionCount == 0,
              "P3 stop-first version-gate handoff leaves server idle and resurrects zero connections: \(server.resources)")
    }
}

func matchRoomMultilinkTCPClassifierValidationTests() {
    let host = tcpTestHost()
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, multilink: host,
                                                pathClassifier: { _ in .bluetooth })
    let endpoint = try! server.start()
    let member = tcpTestMember()
    let connection = tcpTestAttachIfPossible(member, endpoint: endpoint, kind: .bluetooth, instance: 1)
    check(member.localMemberID == nil && host.confirmedState?.assignments.count == 1,
          "P3 TCP cannot be classified as Bluetooth")
    member.stop()
    connection?.stopAndWait()
    host.stop()
    server.stop()
    let invalid = MatchRoomTransportEndpoint(host: "127.0.0.1", port: 0)
    do {
        _ = try MatchRoomTCPMultilinkConnection.connect(endpoint: invalid, binding: .loopback)
        check(false, "P3 TCP connect rejects port zero")
    } catch let error as MatchRoomTransportError {
        check(error == .invalidAddress(invalid.host), "P3 TCP connect rejects port zero explicitly")
    } catch {
        check(false, "P3 TCP connect uses the documented address error")
    }
}

func matchRoomMultilinkTCPLegacyAlreadyRunningTests() {
    let legacy = roomWireHost()
    let endpoint = try! legacy.start()
    let host = tcpTestHost()
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0,
                                                legacy: legacy, multilink: host,
                                                pathClassifier: { _ in .ethernet })
    check((try? server.start()) == nil && legacy.isRunning && legacy.boundEndpoint == endpoint,
          "P3 a shared entry rejects an independently running legacy owner without taking it over")
    check(server.resources.isIdle, "P3 rejected legacy handoff leaves no shared listener resources")
    server.stop()
    _ = legacy.stop()
}

func matchRoomMultilinkTCPResourceAccountingTests() {
    let legacy = roomWireHost()
    let host = tcpTestHost()
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0,
                                                legacy: legacy, multilink: host,
                                                pathClassifier: { _ in .ethernet })
    let endpoint = try! server.start()
    _ = legacy.createRoom(name: "Legacy")
    let legacyClient = roomWireClient(endpoint: endpoint, seed: 0x1234)
    try! legacyClient.start()
    legacyClient.join(code: legacy.roomCode!, name: "Legacy Member")
    let member = tcpTestMember()
    let connection = tcpTestAttach(member, endpoint: endpoint, kind: .ethernet, instance: 1)
    check(roomWireWait(6) { legacyClient.memberID != nil && member.localMemberID == tcpTestMemberID }
          && server.resources.openSockets == legacy.connectionResources.openSockets + 2,
          "P3 one v1 socket, one v2 socket and one shared listener are counted exactly once: \(server.resources)")
    member.stop()
    connection.stopAndWait()
    _ = legacyClient.stop()
    host.stop()
    server.stop()
    check(server.resources.isIdle, "P3 resource accounting remains idle after complete cleanup")
}

func matchRoomMultilinkTCPRetiredConnectionReleaseTests() {
    let host = tcpTestHost()
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, multilink: host,
                                                pathClassifier: { _ in .ethernet })
    let endpoint = try! server.start()
    weak var retired: MatchRoomTCPMultilinkConnection?
    for index in 0..<4 {
        let member = tcpTestMember()
        var connection: MatchRoomTCPMultilinkConnection? = tcpTestAttachIfPossible(member,
            endpoint: endpoint, kind: .ethernet, instance: UInt64(index + 1))
        retired = connection
        member.stop()
        connection?.stopAndWait()
        connection = nil
        host.removePeer(tcpTestMemberID)
    }
    check(retired == nil, "P3 closed TCP connections are released without polling the resources getter")
    host.stop()
    server.stop()
}

func matchRoomMultilinkTCPStartStopSerializationTests() {
    let host = tcpTestHost()
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, multilink: host,
                                                pathClassifier: { _ in .ethernet })
    let endpoint = try! server.start()
    let member = tcpTestMember()
    let connection = tcpTestAttach(member, endpoint: endpoint, kind: .ethernet, instance: 1)
    check(roomWireWait(6) { member.localMemberID == tcpTestMemberID }, "P3 start/stop fixture joins")
    let match = tcpTestReadyMatch(host, member)
    _ = host.update(match, kind: .matchStart, at: MatchRoomSystemClock().now())
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    host.onEffects = { effects in
        if effects.contains(where: {
            if case .localDisableAndAbort = $0 { return true }
            return false
        }) {
            entered.signal()
            _ = release.wait(timeout: .now() + 3)
        }
    }
    let stopped = DispatchGroup()
    stopped.enter()
    DispatchQueue.global().async {
        server.stop()
        stopped.leave()
    }
    check(entered.wait(timeout: .now() + 3) == .success, "P3 stop reaches the controlled handoff barrier")
    let restarted = DispatchGroup()
    let restartLock = NSLock()
    var restartEndpoint: MatchRoomTransportEndpoint?
    restarted.enter()
    DispatchQueue.global().async {
        let endpoint = try? server.start()
        restartLock.lock()
        restartEndpoint = endpoint
        restartLock.unlock()
        restarted.leave()
    }
    _ = restarted.wait(timeout: .now() + 0.1)
    restartLock.lock()
    let acceptedEndpoint = restartEndpoint
    restartLock.unlock()
    check(acceptedEndpoint == nil && server.boundEndpoint == nil,
          "P3 start cannot create a listener while stop still owns the handoff")
    release.signal()
    _ = stopped.wait(timeout: .now() + 5)
    _ = restarted.wait(timeout: .now() + 5)
    connection.stopAndWait()
    member.stop()
    server.stop()
}
