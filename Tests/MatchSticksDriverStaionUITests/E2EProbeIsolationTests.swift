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
    Thread.sleep(forTimeInterval: 0.05)
    publish()
    for _ in 0..<4 {
        guard let frame = NT4Server.readTestFrame(sock) else { return nil }
        if frame.opcode == 0x2 { return frame.payload }
    }
    return nil
}

@MainActor
func autoSimNT4LoopbackTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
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
    check(validSchedule.delays == [1, 4, 40], "valid probe schedules enable, disable and quit callbacks")
    validSchedule.run(0)
    check(valid.enabled, "valid loopback session enables at the first callback")
    validSchedule.run(1)
    check(!valid.enabled, "valid loopback session disables at its ordinary probe deadline")
    validSchedule.run(2)
    check(valid.enabled && validSchedule.delays.count == 4,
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
    targetBeforeQuitSchedule.run(2)
    check(targetBeforeQuit.enabled && targetBeforeQuitSchedule.actions.count == 4,
          "second-wait fixture is enabled before changing target")
    targetBeforeQuit.manualIP = "192.0.2.2"
    targetBeforeQuitSchedule.run(3)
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
    check(reconnectedSchedule.actions.count == 3, "same-address reconnect does not duplicate the old probe")
    reconnectedSchedule.run(0)
    reconnectedSchedule.run(2)
    check(!reconnected.enabled && reconnectedSchedule.terminations == 0,
          "old callbacks cannot enable or quit a disconnected and reconnected session")
    reconnected.setEnabled(true)
    reconnectedSchedule.run(1)
    check(reconnected.enabled, "old delayed disable cannot operate the replacement session")
    check(reconnectedSchedule.actions.count == 3 && reconnectedSchedule.terminations == 0,
          "reconnecting to the same address never revives the old quit chain")
    reconnected.setEnabled(false)

    let (refused, refusedSchedule) = makeE2EProbeModel()
    armE2EProbe(refused)
    refused.robotStatus.estop = true
    refusedSchedule.run(2)
    check(!refused.enabled && refusedSchedule.actions.count == 3 && refusedSchedule.terminations == 0,
          "a refused quit-probe enable never schedules termination")
}
