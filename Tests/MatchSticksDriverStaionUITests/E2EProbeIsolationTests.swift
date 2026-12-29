import AppKit
import DSCore

@MainActor
private final class E2EProbeSchedule {
    var delays: [TimeInterval] = []
    var actions: [() -> Void] = []
    var terminations = 0

    func run(_ index: Int) {
        guard actions.indices.contains(index) else { return }
        actions[index]()
    }
}

@MainActor
private func makeE2EProbeModel() -> (DSModel, E2EProbeSchedule) {
    let schedule = E2EProbeSchedule()
    let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    model.hidPoller = { [] }
    model.practiceAudio.playHandler = { _ in }
    model.practiceAudio.finishHandler = {}
    model.estopSoundPlayer = {}
    model.soundsEnabled = false
    model.enableDisableSoundsEnabled = false
    model.e2eScheduleAfterForTest = { delay, action in
        schedule.delays.append(delay)
        schedule.actions.append(action)
    }
    model.e2eMainThreadQuietForTest = { true }
    model.e2eTerminateForTest = { schedule.terminations += 1 }
    model.manualIP = "127.0.0.1"
    return (model, schedule)
}

@MainActor
private func armE2EProbe(_ model: DSModel) {
    model.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
}

@MainActor
private func mrcListeningEndpoint(_ server: NT4Server) -> (host: String, port: UInt16)? {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let endpoint = server.listeningEndpoint { return endpoint }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return nil
}

@MainActor
private func mrcTestSendSubscription(_ sock: Int32) {
    let payload = Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"/Dscomm/Control/\"],\"subuid\":7,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8)
    var frame = Data([0x81])
    let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
    if payload.count < 126 {
        frame.append(UInt8(0x80 | payload.count))
    } else {
        frame.append(0x80 | 126)
        frame.append(UInt8(payload.count >> 8)); frame.append(UInt8(payload.count & 0xFF))
    }
    frame.append(contentsOf: mask)
    var masked = [UInt8](payload)
    for index in masked.indices { masked[index] ^= mask[index % 4] }
    frame.append(contentsOf: masked)
    _ = SocketCompat.sendData(sock, frame)
}

@MainActor
private func mrcTestControlFrame(host: String, port: UInt16, publish: () -> Void) -> Data? {
    let sock = SocketCompat.tcpSocket()
    guard sock >= 0, var address = SocketCompat.address(host, port: port) else { return nil }
    guard SocketCompat.connectSocket(sock, &address) == 0 else {
        SocketCompat.closeSocket(sock)
        return nil
    }
    defer { SocketCompat.closeSocket(sock) }
    SocketCompat.setReceiveTimeout(sock, seconds: 1)
    let handshake = "GET /nt HTTP/1.1\r\nHost: \(host):\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    _ = SocketCompat.sendData(sock, Data(handshake.utf8))
    var header = Data()
    var byte: UInt8 = 0
    while header.count < 4096 {
        guard SocketCompat.receive(sock, &byte, 1) == 1 else { return nil }
        header.append(byte)
        if header.suffix(4) == Data([0x0D, 0x0A, 0x0D, 0x0A]) { break }
    }
    guard String(decoding: header, as: UTF8.self).contains("101") else { return nil }
    mrcTestSendSubscription(sock)
    guard mrcWaitForTopicAnnounce(maxFrames: 64, deadline: Date().addingTimeInterval(3), readFrame: {
        NT4Server.readTestFrame(sock)
    }) else { return nil }
    publish()
    return mrcReadBinaryValueFrame(maxFrames: 64, deadline: Date().addingTimeInterval(3), readFrame: {
        NT4Server.readTestFrame(sock)
    })
}

private let mrcControlDataTopicName = "/Dscomm/Control/ControlData"

private func mrcFrameAnnouncesTopic(_ frame: (opcode: UInt8, payload: Data), topic: String) -> Bool {
    guard frame.opcode == 0x1,
          let array = try? JSONSerialization.jsonObject(with: frame.payload) as? [[String: Any]] else { return false }
    return array.contains { event in
        guard (event["method"] as? String) == "announce",
              let params = event["params"] as? [String: Any] else { return false }
        return (params["name"] as? String) == topic
    }
}

private func mrcWaitForTopicAnnounce(topic: String = mrcControlDataTopicName,
                                     maxFrames: Int,
                                     deadline: Date,
                                     now: () -> Date = { Date() },
                                     readFrame: () -> (opcode: UInt8, payload: Data)?) -> Bool {
    guard maxFrames > 0 else { return false }
    for _ in 0..<maxFrames {
        guard now() < deadline else { return false }
        guard let frame = readFrame() else { return false }
        if mrcFrameAnnouncesTopic(frame, topic: topic) { return true }
    }
    return false
}

private func mrcReadBinaryValueFrame(maxFrames: Int,
                                     deadline: Date,
                                     now: () -> Date = { Date() },
                                     readFrame: () -> (opcode: UInt8, payload: Data)?) -> Data? {
    guard maxFrames > 0 else { return nil }
    for _ in 0..<maxFrames {
        guard now() < deadline else { return nil }
        guard let frame = readFrame() else { return nil }
        if frame.opcode == 0x2 { return frame.payload }
        if frame.opcode == 0x8 { return nil }
    }
    return nil
}

private func mrcTestServerFrame(opcode: UInt8, payload: Data) -> Data {
    var frame = Data([0x80 | opcode])
    if payload.count < 126 {
        frame.append(UInt8(payload.count))
    } else {
        frame.append(126)
        frame.append(UInt8((payload.count >> 8) & 0xFF))
        frame.append(UInt8(payload.count & 0xFF))
    }
    frame.append(payload)
    return frame
}

private func mrcTestTextPayload(_ events: [[String: Any]]) -> Data {
    (try? JSONSerialization.data(withJSONObject: events)) ?? Data()
}

private func mrcTestAnnouncePayload(name: String, id: Int) -> Data {
    mrcTestTextPayload([["method": "announce", "params": ["name": name, "id": id, "type": "raw", "properties": [String: Any]()]]])
}

private func mrcTestRecvExact(_ fd: Int32, _ count: Int) -> Data? {
    var out: [UInt8] = []
    out.reserveCapacity(count)
    while out.count < count {
        var chunk = [UInt8](repeating: 0, count: count - out.count)
        let got = chunk.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return SocketCompat.receive(fd, base, raw.count)
        }
        guard got > 0 else { return nil }
        out.append(contentsOf: chunk[0..<got])
    }
    return Data(out)
}

private func mrcTestReadClientFrame(_ fd: Int32) -> (opcode: UInt8, masked: Bool, payload: Data)? {
    guard let header = mrcTestRecvExact(fd, 2) else { return nil }
    let bytes = [UInt8](header)
    let opcode = bytes[0] & 0x0F
    let masked = (bytes[1] & 0x80) != 0
    var length = Int(bytes[1] & 0x7F)
    if length == 126 {
        guard let ext = mrcTestRecvExact(fd, 2) else { return nil }
        let e = [UInt8](ext)
        length = Int(e[0]) << 8 | Int(e[1])
    } else if length == 127 {
        guard let ext = mrcTestRecvExact(fd, 8) else { return nil }
        var value: UInt64 = 0
        for b in ext { value = (value << 8) | UInt64(b) }
        guard value <= 1_048_576 else { return nil }
        length = Int(value)
    }
    guard length <= 1_048_576 else { return nil }
    var mask: [UInt8] = []
    if masked {
        guard let m = mrcTestRecvExact(fd, 4) else { return nil }
        mask = [UInt8](m)
    }
    guard let rawPayload = mrcTestRecvExact(fd, length) else { return nil }
    var payload = [UInt8](rawPayload)
    if masked {
        for index in payload.indices { payload[index] ^= mask[index % 4] }
    }
    return (opcode, masked, Data(payload))
}

private final class MRCSubscribePeerState: @unchecked Sendable {
    let lock = NSLock()
    var sawSubscribe = false
    var subscriptionActive = false
    var publishCalls = 0
    var publishBeforeSubscription = false
    var publishAfterSubscription = false
}

private struct MRCDelayedExchangeResult {
    var payload: Data?
    var sawSubscribe: Bool
    var subscriptionActive: Bool
    var publishCalls: Int
    var publishBeforeSubscription: Bool
    var publishAfterSubscription: Bool
    var peerFinished: Bool
}

// 回环对端复刻 NT4Server 语义：setSubscriptions 之前到达的 publish 因无订阅者被 set 丢弃，激活后才发 announce。
@MainActor
private func mrcRunDelayedSubscribeExchange(serverDelay: TimeInterval, sentinel: Data) -> MRCDelayedExchangeResult {
    let state = MRCSubscribePeerState()
    let publishSemaphore = DispatchSemaphore(value: 0)
    let peerDone = DispatchSemaphore(value: 0)
    let listenSock = SocketCompat.tcpSocket()
    guard listenSock >= 0 else {
        return MRCDelayedExchangeResult(payload: nil, sawSubscribe: false, subscriptionActive: false,
                                        publishCalls: 0, publishBeforeSubscription: false,
                                        publishAfterSubscription: false, peerFinished: false)
    }
    SocketCompat.setReuseAddress(listenSock)
    var bindAddr = SocketCompat.loopbackAddress(port: 0)
    guard SocketCompat.bindSocket(listenSock, &bindAddr) == 0,
          SocketCompat.listenSocket(listenSock, backlog: 4) == 0,
          let bound = SocketCompat.localAddress(listenSock) else {
        SocketCompat.closeSocket(listenSock)
        return MRCDelayedExchangeResult(payload: nil, sawSubscribe: false, subscriptionActive: false,
                                        publishCalls: 0, publishBeforeSubscription: false,
                                        publishAfterSubscription: false, peerFinished: false)
    }
    let port = SocketCompat.port(of: bound)

    let peer = Thread {
        defer { peerDone.signal() }
        guard SocketCompat.waitReadable(listenSock, timeoutMs: 3000) else { return }
        let client = SocketCompat.acceptSocket(listenSock)
        guard client >= 0 else { return }
        defer { SocketCompat.closeSocket(client) }
        SocketCompat.setNoDelay(client)
        SocketCompat.setReceiveTimeout(client, seconds: 2)

        var header = Data()
        var byte: UInt8 = 0
        while header.count < 4096 {
            guard SocketCompat.receive(client, &byte, 1) == 1 else { return }
            header.append(byte)
            if header.suffix(4) == Data([0x0D, 0x0A, 0x0D, 0x0A]) { break }
        }
        guard String(decoding: header, as: UTF8.self).contains("Sec-WebSocket-Key") else { return }
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        guard SocketCompat.sendAll(client, Data(response.utf8)) else { return }

        guard let subscribe = mrcTestReadClientFrame(client),
              subscribe.opcode == 0x1, subscribe.masked,
              String(decoding: subscribe.payload, as: UTF8.self).contains("\"subscribe\"") else { return }
        state.lock.lock()
        state.sawSubscribe = true
        state.lock.unlock()

        let activateAt = Date().addingTimeInterval(serverDelay)
        if publishSemaphore.wait(timeout: DispatchTime.now() + max(0, serverDelay)) == .success {
            state.lock.lock()
            state.publishCalls += 1
            state.publishBeforeSubscription = true
            state.lock.unlock()
        }
        let remaining = activateAt.timeIntervalSinceNow
        if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }

        state.lock.lock()
        state.subscriptionActive = true
        let alreadyPublished = state.publishBeforeSubscription
        state.lock.unlock()

        let otherBefore = mrcTestServerFrame(opcode: 0x1, payload: mrcTestAnnouncePayload(name: "/Dscomm/Control/AlphaOther", id: 3))
        let otherBefore2 = mrcTestServerFrame(opcode: 0x1, payload: mrcTestAnnouncePayload(name: "/Dscomm/Control/MiddleOther", id: 2))
        let controlAnnounce = mrcTestServerFrame(opcode: 0x1, payload: mrcTestAnnouncePayload(name: mrcControlDataTopicName, id: 1))
        let otherAfter = mrcTestServerFrame(opcode: 0x1, payload: mrcTestAnnouncePayload(name: "/Dscomm/Control/ZetaOther", id: 4))
        guard SocketCompat.sendAll(client, otherBefore), SocketCompat.sendAll(client, otherBefore2),
              SocketCompat.sendAll(client, controlAnnounce), SocketCompat.sendAll(client, otherAfter) else { return }

        if !alreadyPublished {
            guard publishSemaphore.wait(timeout: .now() + 2) == .success else { return }
            state.lock.lock()
            state.publishCalls += 1
            let active = state.subscriptionActive
            if active { state.publishAfterSubscription = true }
            state.lock.unlock()
            guard active else { return }
            _ = SocketCompat.sendAll(client, mrcTestServerFrame(opcode: 0x2, payload: sentinel))
        }
    }
    peer.name = "mrc-test-delayed-subscribe-peer"
    peer.start()

    let payload = mrcTestControlFrame(host: "127.0.0.1", port: port, publish: {
        publishSemaphore.signal()
    })
    let peerFinished = peerDone.wait(timeout: .now() + 3) == .success
    SocketCompat.closeSocket(listenSock)

    state.lock.lock()
    defer { state.lock.unlock() }
    return MRCDelayedExchangeResult(payload: payload,
                                    sawSubscribe: state.sawSubscribe,
                                    subscriptionActive: state.subscriptionActive,
                                    publishCalls: state.publishCalls,
                                    publishBeforeSubscription: state.publishBeforeSubscription,
                                    publishAfterSubscription: state.publishAfterSubscription,
                                    peerFinished: peerFinished)
}

@MainActor
private func mrcSubscriptionHandshakeSelfTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let target = mrcControlDataTopicName
    let matching = (opcode: UInt8(0x1), payload: mrcTestAnnouncePayload(name: target, id: 1))
    let other = (opcode: UInt8(0x1), payload: mrcTestAnnouncePayload(name: "/Dscomm/Control/Other", id: 2))
    let prefixSharing = (opcode: UInt8(0x1), payload: mrcTestAnnouncePayload(name: target + "Extra", id: 3))

    check(mrcFrameAnnouncesTopic(matching, topic: target), "announce parser accepts matching ControlData announce text frame")
    let batched = (opcode: UInt8(0x1), payload: mrcTestTextPayload([
        ["method": "announce", "params": ["name": "/Dscomm/Control/Other"]],
        ["method": "announce", "params": ["name": target]]
    ]))
    check(mrcFrameAnnouncesTopic(batched, topic: target), "announce parser finds matching announce inside multi-event JSON array")

    let nonAnnounceMethod = (opcode: UInt8(0x1), payload: mrcTestTextPayload([["method": "publish", "params": ["name": target]]]))
    let missingParams = (opcode: UInt8(0x1), payload: mrcTestTextPayload([["method": "announce"]]))
    let nonStringName = (opcode: UInt8(0x1), payload: mrcTestTextPayload([["method": "announce", "params": ["name": 123]]]))
    let objectNotArray = (opcode: UInt8(0x1),
                          payload: (try? JSONSerialization.data(withJSONObject: ["method": "announce", "params": ["name": target]])) ?? Data())
    let nonObjectArray = (opcode: UInt8(0x1), payload: Data("[\"announce\"]".utf8))
    let emptyArray = (opcode: UInt8(0x1), payload: Data("[]".utf8))
    let malformed = (opcode: UInt8(0x1), payload: Data("{\"method\":".utf8))
    let binarySamePayload = (opcode: UInt8(0x2), payload: matching.payload)
    check(!mrcFrameAnnouncesTopic(other, topic: target)
          && !mrcFrameAnnouncesTopic(prefixSharing, topic: target)
          && !mrcFrameAnnouncesTopic(nonAnnounceMethod, topic: target)
          && !mrcFrameAnnouncesTopic(missingParams, topic: target)
          && !mrcFrameAnnouncesTopic(nonStringName, topic: target)
          && !mrcFrameAnnouncesTopic(objectNotArray, topic: target)
          && !mrcFrameAnnouncesTopic(nonObjectArray, topic: target)
          && !mrcFrameAnnouncesTopic(emptyArray, topic: target)
          && !mrcFrameAnnouncesTopic(malformed, topic: target)
          && !mrcFrameAnnouncesTopic(binarySamePayload, topic: target),
          "announce parser rejects other topics, prefix-sharing names, non-announce, non-array and malformed frames")
    check(!mrcFrameAnnouncesTopic(matching, topic: "/Dscomm/Control/Other"),
          "announce parser honors exact requested topic rather than prefix")

    let binaryNoise = (opcode: UInt8(0x2), payload: Data([0x81, 0x00]))
    let mixedQueue: [(opcode: UInt8, payload: Data)?] = [other, nonAnnounceMethod, binaryNoise, malformed, matching, binaryNoise]
    var mixedReads = 0
    let mixedOK = mrcWaitForTopicAnnounce(maxFrames: 16, deadline: Date().addingTimeInterval(1), readFrame: {
        let next = mixedReads < mixedQueue.count ? mixedQueue[mixedReads] : nil
        mixedReads += 1
        return next
    })
    check(mixedOK && mixedReads == 5, "bounded announce wait skips other topics and non-announce frames and stops at target announce")

    var timeoutReads = 0
    let timeoutOK = mrcWaitForTopicAnnounce(maxFrames: 16, deadline: Date().addingTimeInterval(1), readFrame: {
        timeoutReads += 1
        return timeoutReads == 1 ? other : nil
    })
    check(!timeoutOK && timeoutReads == 2, "bounded announce wait fails closed when read times out or hits EOF")

    var floodReads = 0
    let floodOK = mrcWaitForTopicAnnounce(maxFrames: 5, deadline: Date().addingTimeInterval(60), readFrame: {
        floodReads += 1
        return other
    })
    check(!floodOK && floodReads == 5, "bounded announce wait stops at frame budget under endless non-matching frames")

    let fixedNow = Date()
    var expiredReads = 0
    let expiredOK = mrcWaitForTopicAnnounce(maxFrames: 5, deadline: fixedNow, now: { fixedNow }, readFrame: {
        expiredReads += 1
        return matching
    })
    check(!expiredOK && expiredReads == 0, "bounded announce wait fails closed immediately once deadline is reached")

    let sentinel = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let binaryPayload = (opcode: UInt8(0x2), payload: sentinel)
    let postQueue: [(opcode: UInt8, payload: Data)?] = [matching, other, binaryPayload]
    var postReads = 0
    let postValue = mrcReadBinaryValueFrame(maxFrames: 8, deadline: Date().addingTimeInterval(1), readFrame: {
        let next = postReads < postQueue.count ? postQueue[postReads] : nil
        postReads += 1
        return next
    })
    check(postValue == sentinel && postReads == 3, "post-publish binary reader skips leftover announce text frames before binary value")

    var postTimeoutReads = 0
    let postTimeoutValue = mrcReadBinaryValueFrame(maxFrames: 8, deadline: Date().addingTimeInterval(1), readFrame: {
        postTimeoutReads += 1
        return postTimeoutReads == 1 ? matching : nil
    })
    check(postTimeoutValue == nil && postTimeoutReads == 2, "post-publish binary reader fails closed with nil on timeout or EOF")

    var postFloodReads = 0
    let postFloodValue = mrcReadBinaryValueFrame(maxFrames: 4, deadline: Date().addingTimeInterval(60), readFrame: {
        postFloodReads += 1
        return matching
    })
    check(postFloodValue == nil && postFloodReads == 4, "post-publish binary reader fails closed with nil when frame budget exhausts")

    var postExpiredReads = 0
    let postExpiredValue = mrcReadBinaryValueFrame(maxFrames: 4, deadline: fixedNow, now: { fixedNow }, readFrame: {
        postExpiredReads += 1
        return binaryPayload
    })
    check(postExpiredValue == nil && postExpiredReads == 0, "post-publish binary reader fails closed with nil on expired deadline")

    let delayed = mrcRunDelayedSubscribeExchange(serverDelay: 0.25, sentinel: sentinel)
    check(delayed.peerFinished && delayed.sawSubscribe && delayed.subscriptionActive
          && delayed.publishCalls == 1 && !delayed.publishBeforeSubscription && delayed.publishAfterSubscription,
          "controlled 250ms subscription delay publishes only after ControlData announce and never early (#521)")
    check(delayed.payload == sentinel,
          "controlled 250ms subscription delay still delivers published binary payload (#521)")

    let multiServer = NT4Server(port: 0)
    multiServer.start(loopbackOnly: true)
    multiServer.publish(name: "/Dscomm/Control/ZetaOther", type: "raw")
    multiServer.publish(name: mrcControlDataTopicName, type: "proto:mrc.proto.ProtobufControlData")
    multiServer.publish(name: "/Dscomm/Control/AlphaOther", type: "raw")
    if let multiEndpoint = mrcListeningEndpoint(multiServer) {
        let multiRaw = Data([0x10, 0x20, 0x30, 0x40])
        let multiFrame = mrcTestControlFrame(host: "127.0.0.1", port: multiEndpoint.port, publish: {
            multiServer.set(name: mrcControlDataTopicName, .raw(multiRaw))
        })
        let multiValue = ((try? MsgPack.unpackAll(multiFrame ?? Data())) as? [[Any]])?.first
        check(multiValue?.count == 4 && multiValue?[3] as? Data == multiRaw,
              "real NT4Server with multiple /Dscomm/Control/* topics delivers ControlData after announce sync")
    } else {
        check(false, "real multi-topic NT4Server starts a loopback listener")
    }
    multiServer.stop()
}

@MainActor
func autoSimNT4LoopbackTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    mrcSubscriptionHandshakeSelfTests(check)
    if DSModel.isAutoSim {
        let startupServer = NT4Server(port: 0)
        let startup = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap(), nt4Server: startupServer)
        startup.protocolKind = .mrc
        startup.configureMRCTransportIfNeeded()
        let startupEndpoint = mrcListeningEndpoint(startupServer)
        check(startup.mrcNT4IsRunningForTest && startupEndpoint?.host == "127.0.0.1",
              "AUTO_SIM startup MRC selection creates a real loopback listener")
        check(startup.mrcTickHookInstalledForTest, "AUTO_SIM startup MRC selection installs the real ControlData hook")
        startupServer.stop()

        let runtimeServer = NT4Server(port: 0)
        let runtime = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap(),
                              transportStartedForTest: true, nt4Server: runtimeServer)
        runtime.shortcuts.refresh()
        check(runtime.globalEstopReady, "AUTO_SIM NT4 regression uses an already-authorized tap")
        runtime.protocolKind = .mrc
        guard let endpoint = mrcListeningEndpoint(runtimeServer) else {
            check(false, "AUTO_SIM runtime NI to MRC switch actually starts NT4")
            runtimeServer.stop()
            return
        }
        check(runtime.mrcNT4IsRunningForTest && endpoint.host == "127.0.0.1" && endpoint.port != 0,
              "AUTO_SIM runtime MRC switch binds the actual listener to loopback")
        var snapshot = DSClient.Snapshot()
        snapshot.control.enabled = true
        var control = ControlWord()
        control.enabled = true
        let expected = DSModel.makeMRCControlData(snapshot: snapshot, control: control, opModeHash: 0)
        let loopback = mrcTestControlFrame(host: "127.0.0.1", port: endpoint.port, publish: {
            runtime.mrcTickHookForTest?(snapshot, control)
        })
        let loopbackValue = ((try? MsgPack.unpackAll(loopback ?? Data())) as? [[Any]])?.first
        check(loopbackValue?.count == 4 && loopbackValue?[3] as? Data == expected,
              "AUTO_SIM loopback NT4 client receives the real enabled ControlData")
        let outsideHost = SocketCompat.resolveIPv4Hosts(ProcessInfo.processInfo.hostName).first { !$0.hasPrefix("127.") }
        if let outsideHost {
            let outside = mrcTestControlFrame(host: outsideHost, port: endpoint.port, publish: {
                runtime.mrcTickHookForTest?(snapshot, control)
            })
            check(outside == nil, "AUTO_SIM non-loopback client cannot receive the simulated enabled ControlData")
        } else {
            check(false, "AUTO_SIM NT4 test needs a non-loopback local IPv4")
        }
        runtimeServer.stop()
    } else {
        let server = NT4Server(port: 0)
        let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap(), nt4Server: server)
        model.protocolKind = .mrc
        model.configureMRCTransportIfNeeded()
        let endpoint = mrcListeningEndpoint(server)
        check(model.mrcNT4IsRunningForTest && endpoint?.host == "0.0.0.0",
              "ordinary manual MRC keeps the original wildcard LAN listener")
        server.stop()
    }
}

@MainActor
func e2eProbeIsolationTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard DSModel.isAutoSim else {
        let (model, schedule) = makeE2EProbeModel()
        model.manualIP = "localhost"
        armE2EProbe(model)
        check(schedule.actions.isEmpty && !model.enabled && schedule.terminations == 0,
              "ordinary manual localhost session never arms the AUTO_SIM probes")
        model.applyE2EProbeCommand(true)
        check(!model.enabled, "ordinary manual localhost cannot use the AUTO_SIM enable exception")
        let missing = TestStopTap(enabled: false)
        missing.permissionGranted = false
        let gated = DSModel(persistenceEnabled: false, globalStopTap: missing)
        gated.commState = .connected(host: "localhost")
        gated.setEnabled(true)
        check(!gated.enabled && !gated.globalEstopReady,
              "ordinary manual localhost still requires real Input Monitoring permission")
        return
    }

    let oldEnable = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_E2E_ENABLE_PROBE"]
    let oldQuit = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_E2E_QUIT_PROBE"]
    let oldSupport = ProcessInfo.processInfo.environment[AppSupportDirectory.overrideEnvironmentKey]
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-probe-isolation-\(UUID().uuidString)")
    setenv("MATCHSTICKS_DRIVER_STAION_E2E_ENABLE_PROBE", "3", 1)
    setenv("MATCHSTICKS_DRIVER_STAION_E2E_QUIT_PROBE", "40", 1)
    setenv(AppSupportDirectory.overrideEnvironmentKey, scratch.path, 1)
    defer {
        if let oldEnable { setenv("MATCHSTICKS_DRIVER_STAION_E2E_ENABLE_PROBE", oldEnable, 1) } else { unsetenv("MATCHSTICKS_DRIVER_STAION_E2E_ENABLE_PROBE") }
        if let oldQuit { setenv("MATCHSTICKS_DRIVER_STAION_E2E_QUIT_PROBE", oldQuit, 1) } else { unsetenv("MATCHSTICKS_DRIVER_STAION_E2E_QUIT_PROBE") }
        if let oldSupport { setenv(AppSupportDirectory.overrideEnvironmentKey, oldSupport, 1) } else { unsetenv(AppSupportDirectory.overrideEnvironmentKey) }
        try? FileManager.default.removeItem(at: scratch)
    }

    let (valid, validSchedule) = makeE2EProbeModel()
    valid.shortcuts.refresh()
    check(valid.globalEstopReady, "probe tests remain constrained even with Input Monitoring authorized")
    armE2EProbe(valid)
    check(validSchedule.delays == [1, 40], "quiet probe initially schedules enable check and quit callbacks")
    validSchedule.run(0)
    check(valid.enabled && validSchedule.delays == [1, 40, 3],
          "quiet loopback session enables at first check and schedules disable relative to actual enable")
    validSchedule.run(2)
    check(!valid.enabled, "valid loopback session disables at its ordinary probe deadline")
    validSchedule.run(1)
    check(valid.enabled && validSchedule.actions.count == 4,
          "valid quit probe enables before scheduling its second callback")
    validSchedule.run(3)
    check(validSchedule.terminations == 1, "valid loopback session requests normal termination")
    valid.setEnabled(false)

    let (targetBeforeEnable, targetBeforeEnableSchedule) = makeE2EProbeModel()
    armE2EProbe(targetBeforeEnable)
    targetBeforeEnable.manualIP = "192.0.2.2"
    for index in targetBeforeEnableSchedule.actions.indices { targetBeforeEnableSchedule.run(index) }
    check(!targetBeforeEnable.enabled && targetBeforeEnableSchedule.terminations == 0,
          "changing target during the first wait invalidates both enable and quit")

    let (targetBeforeQuit, targetBeforeQuitSchedule) = makeE2EProbeModel()
    armE2EProbe(targetBeforeQuit)
    targetBeforeQuitSchedule.run(1)
    check(targetBeforeQuit.enabled && targetBeforeQuitSchedule.actions.count == 3,
          "quit-probe fixture is enabled before changing target")
    targetBeforeQuit.manualIP = "192.0.2.2"
    targetBeforeQuitSchedule.run(2)
    check(!targetBeforeQuit.enabled && targetBeforeQuitSchedule.terminations == 0,
          "changing target during the second wait disables without terminating the replacement session")

    for (configured, peer) in [("192.0.2.2", "127.0.0.1"), ("127.0.0.1", "192.0.2.2")] {
        let (model, schedule) = makeE2EProbeModel()
        model.manualIP = configured
        model.handleClientEventForTest(.commState(.connected(host: peer)))
        check(schedule.actions.isEmpty && !model.enabled && schedule.terminations == 0,
              "configured=\(configured), peer=\(peer): both sides must be loopback before arming")
    }

    let (returnedTarget, returnedTargetSchedule) = makeE2EProbeModel()
    armE2EProbe(returnedTarget)
    returnedTarget.manualIP = "192.0.2.2"
    returnedTarget.manualIP = "127.0.0.1"
    for index in returnedTargetSchedule.actions.indices { returnedTargetSchedule.run(index) }
    check(!returnedTarget.enabled && returnedTargetSchedule.terminations == 0,
          "switching away and back to the same target invalidates the old callbacks")

    let (reconnected, reconnectedSchedule) = makeE2EProbeModel()
    armE2EProbe(reconnected)
    reconnected.handleClientEventForTest(.commState(.searching))
    reconnected.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
    check(reconnectedSchedule.actions.count == 2, "same-address reconnect does not duplicate the old probe")
    reconnectedSchedule.run(0)
    reconnectedSchedule.run(1)
    check(!reconnected.enabled && reconnectedSchedule.terminations == 0,
          "old callbacks cannot enable or quit a disconnected and reconnected session")
    reconnected.setEnabled(true)
    for index in reconnectedSchedule.actions.indices { reconnectedSchedule.run(index) }
    check(reconnected.enabled, "old probe callbacks cannot operate the replacement session")
    check(reconnectedSchedule.actions.count == 2 && reconnectedSchedule.terminations == 0,
          "reconnecting to the same address never revives the old quit chain")
    reconnected.setEnabled(false)

    let (refused, refusedSchedule) = makeE2EProbeModel()
    armE2EProbe(refused)
    refused.robotStatus.estop = true
    refusedSchedule.run(1)
    check(!refused.enabled && refusedSchedule.actions.count == 2 && refusedSchedule.terminations == 0,
          "a refused quit-probe enable never schedules termination")

    // #494 冷启动平稳闸门：主线程未平稳时探针顺延而不强行使能，平稳后再使能并按实际使能计时完整窗口
    var fakeQuiet = false
    let (settle, settleSchedule) = makeE2EProbeModel()
    settle.e2eMainThreadQuietForTest = { fakeQuiet }
    armE2EProbe(settle)
    settleSchedule.run(0)
    check(!settle.enabled && settleSchedule.delays == [1, 40, 0.25] && settleSchedule.actions.count == 3,
          "unquiet main thread defers first probe enable instead of enabling immediately (#494)")
    settleSchedule.run(2)
    check(!settle.enabled && settleSchedule.delays == [1, 40, 0.25, 0.25] && settleSchedule.actions.count == 4,
          "continued unquiet main thread keeps deferring without enabling")
    fakeQuiet = true
    settleSchedule.run(3)
    check(settle.enabled && settleSchedule.delays == [1, 40, 0.25, 0.25, 3],
          "probe enables once quiet and schedules full enable duration from actual enable")
    settleSchedule.run(4)
    check(!settle.enabled, "deferred probe disables at full window after actual enable")
    settleSchedule.run(0)
    check(!settle.enabled, "completed enable probe cannot be resurrected by replaying an old attempt")

    // 一直不平稳：顺延有有限上限，放弃使能后保持失能（fail-closed），事后转平稳也不复活
    let (never, neverSchedule) = makeE2EProbeModel()
    never.e2eMainThreadQuietForTest = { false }
    armE2EProbe(never)
    neverSchedule.run(0)
    var attemptIndex = 2
    var attemptCount = 1
    while attemptIndex < neverSchedule.actions.count && attemptCount < 100 {
        let current = attemptIndex
        attemptIndex += 1
        attemptCount += 1
        neverSchedule.run(current)
    }
    check(!never.enabled && attemptCount < 100 && attemptCount >= 40 && attemptCount <= 50,
          "never-quiet main thread stops deferring at a finite bound and never enables (attempts=\(attemptCount))")
    never.e2eMainThreadQuietForTest = { true }
    neverSchedule.run(0)
    for index in 2..<neverSchedule.actions.count { neverSchedule.run(index) }
    check(!never.enabled, "giving up at the deferral bound is terminal and stays fail-closed")

    // 真实 HeartbeatBox 平稳度读数（不经测试闭包）：>100ms 心跳间隔记入 sinceLastStall，beat 后 ageSeconds 归零
    let hb = HeartbeatBox()
    hb.beat()
    let hbFresh = hb.quietState()
    check(hbFresh.beatAge < 0.05 && hbFresh.sinceLastStall > 10,
          "fresh HeartbeatBox right after beat reports tiny beatAge and no recent stall")
    Thread.sleep(forTimeInterval: 0.15)
    hb.beat()
    let hbAfterGap = hb.quietState()
    check(hbAfterGap.sinceLastStall < 0.05 && hb.ageSeconds() < 0.05,
          ">100ms gap without beat is recorded as a recent stall while beat still feeds ageSeconds")
    check(hbAfterGap.beatAge < 0.05, "beat immediately after stall still resets beatAge used by watchdog")

    let (realQuietModel, realQuietSchedule) = makeE2EProbeModel()
    realQuietModel.e2eMainThreadQuietForTest = nil
    realQuietModel.beatHeartbeatForAITest()
    armE2EProbe(realQuietModel)
    realQuietSchedule.run(0)
    check(realQuietModel.enabled, "probe with real HeartbeatBox enables when recent window had no stall")

    let (realBusyModel, realBusySchedule) = makeE2EProbeModel()
    realBusyModel.e2eMainThreadQuietForTest = nil
    Thread.sleep(forTimeInterval: 0.15)
    realBusyModel.beatHeartbeatForAITest()
    armE2EProbe(realBusyModel)
    realBusySchedule.run(0)
    check(!realBusyModel.enabled && realBusySchedule.actions.count == 3,
          "probe with real HeartbeatBox refuses to enable right after a >100ms main-thread gap")

    // 退出探针内层终止：不再因窗口内已失能而卡死，但急停、换目标、代际变化仍严格拦截，
    // 并且正常执行与每次拦截都在事件日志留痕，便于区分「未触发 / 守卫拦截 / 调用 NSApp.terminate 后阻塞」（#578）
    let (qDisable, qDisableSchedule) = makeE2EProbeModel()
    armE2EProbe(qDisable)
    qDisableSchedule.run(1)
    check(qDisable.dsEvents.contains { $0.text.contains("已到达触发时间") },
          "quit-probe outer callback logs when its scheduled trigger time arrives (#578)")
    qDisable.setEnabled(false)
    qDisableSchedule.run(2)
    check(qDisableSchedule.terminations == 1,
          "quit-probe termination still runs if already disabled inside its 1s window")
    check(qDisable.dsEvents.contains { $0.text.contains("即将调用 NSApp.terminate 正常退出（enabled=false") },
          "quit-probe logs NSApp.terminate invocation with enabled=false after early disable (#578)")

    let (qEstop, qEstopSchedule) = makeE2EProbeModel()
    armE2EProbe(qEstop)
    qEstopSchedule.run(1)
    qEstop.triggerEstop(source: .globalShortcut)
    qEstopSchedule.run(2)
    check(qEstopSchedule.terminations == 0, "quit-probe termination is still blocked by E-Stop")
    check(qEstop.dsEvents.contains { $0.text.contains("终止阶段被拦截（estopEngaged）") },
          "quit-probe logs explicit estopEngaged block reason instead of returning silently (#578)")

    let (qOuterEstop, qOuterEstopSchedule) = makeE2EProbeModel()
    armE2EProbe(qOuterEstop)
    qOuterEstop.triggerEstop(source: .localShortcut)
    qOuterEstopSchedule.run(1)
    check(!qOuterEstop.enabled && qOuterEstopSchedule.terminations == 0,
          "outer quit-probe enable is blocked when E-Stop is already latched")
    check(qOuterEstop.dsEvents.contains { $0.text.contains("触发阶段被拦截（estopEngaged）") },
          "outer quit-probe logs estopEngaged block reason (#578)")

    let (qTarget, qTargetSchedule) = makeE2EProbeModel()
    armE2EProbe(qTarget)
    qTargetSchedule.run(1)
    qTarget.manualIP = "192.0.2.2"
    qTargetSchedule.run(2)
    check(qTargetSchedule.terminations == 0, "quit-probe termination is still blocked by target change")
    check(qTarget.dsEvents.contains { $0.text.contains("终止阶段被拦截（sessionGenerationChanged）") },
          "quit-probe logs sessionGenerationChanged when target changes before termination (#578)")

    let (qRefused, qRefusedSchedule) = makeE2EProbeModel()
    armE2EProbe(qRefused)
    qRefused.robotStatus.estop = true
    qRefusedSchedule.run(1)
    check(!qRefused.enabled && qRefusedSchedule.terminations == 0,
          "refused quit-probe enable never calls termination")
    check(qRefused.dsEvents.contains { $0.text.contains("安全门拒绝使能") },
          "quit-probe logs explicit refusal when safety gate blocks enable (#578)")

    // #578 E-STOP 来源诊断：不改变 dsEvents 的「E-STOP 触发（Space）」，但向 Diag 写明触发通道
    let diagLogURL = scratch.appendingPathComponent("estop-source-diag.log")
    try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let diagOpened = Diag.setFileOutput(path: diagLogURL.path)
    defer { Diag.clearFileOutputForTest() }
    check(diagOpened, "diagnostic file output opens cleanly for E-STOP source test")
    let (srcGlobal, _) = makeE2EProbeModel()
    srcGlobal.commState = .connected(host: "127.0.0.1")
    srcGlobal.setEnabled(true)
    check(srcGlobal.enabled, "E-STOP source fixture (global) is enabled before Space")
    _ = srcGlobal.shortcuts.handleSafetyKey(code: 49, timestamp: 1001, source: .session)
    let (srcLocal, _) = makeE2EProbeModel()
    srcLocal.commState = .connected(host: "127.0.0.1")
    srcLocal.setEnabled(true)
    check(srcLocal.enabled, "E-STOP source fixture (local) is enabled before Space")
    _ = srcLocal.shortcuts.handleSafetyKey(code: 49, timestamp: 1002, source: .local)
    let (srcButton, _) = makeE2EProbeModel()
    srcButton.triggerEstop(source: .uiButton)
    let diagText = (try? String(contentsOf: diagLogURL, encoding: .utf8)) ?? ""
    check(diagText.contains("E-STOP 来源诊断：source=sessionTap")
          && diagText.contains("E-STOP 来源诊断：source=localKey")
          && diagText.contains("E-STOP 来源诊断：source=uiButton"),
          "Diag log distinguishes global sessionTap, localKey, and uiButton E-STOP origins (#578)")
    check(srcGlobal.dsEvents.contains { $0.text.hasSuffix(tr("E-STOP 触发（Space）")) }
          && srcLocal.dsEvents.contains { $0.text.hasSuffix(tr("E-STOP 触发（Space）")) },
          "dsEvents keeps original E-STOP event format unchanged for compatibility")
}
