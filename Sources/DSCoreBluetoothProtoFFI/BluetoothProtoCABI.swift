import Foundation
import DSCore

// MARK: - 联机练习房间第 6 步蓝牙原型 C ABI（ADR-0030 Stage P1）
//
// 只封装 DSCore 的 Stage P0 纯协议引擎（BT-SAR、UUIDv5、RoomMeta、房主 / 成员蓝牙引擎），
// 供独立 Rust 蓝牙系统 I/O crate（crates/mds-ble）驱动真实硬件使用。
// 安全边界：仅 import Foundation 与 DSCore，零机器人控制、零安全门、零 CoreBridge、零平台蓝牙框架符号。

public typealias MDSBleStartAdvertisingFn = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?,
    UnsafePointer<UInt8>?,
    Int
) -> UInt8
public typealias MDSBleVoidFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
public typealias MDSBleStartScanningFn = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?
) -> UInt8
public typealias MDSBlePeerBoolFn = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> UInt8
public typealias MDSBlePeerVoidFn = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Void
public typealias MDSBleWriteFragmentFn = @convention(c) (
    UnsafeMutableRawPointer?,
    UInt64,
    UnsafePointer<UInt8>?,
    Int
) -> Int32
public typealias MDSBleNegotiatedMTUFn = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Int32
public typealias MDSBleJSONCallbackFn = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?
) -> Void

public struct MDSBleDriverVTable {
    public var startAdvertising: MDSBleStartAdvertisingFn?
    public var stopAdvertising: MDSBleVoidFn?
    public var startScanning: MDSBleStartScanningFn?
    public var stopScanning: MDSBleVoidFn?
    public var openLink: MDSBlePeerBoolFn?
    public var closeLink: MDSBlePeerVoidFn?
    public var writeFragment: MDSBleWriteFragmentFn?
    public var negotiatedMTU: MDSBleNegotiatedMTUFn?
    public var onOutputJSON: MDSBleJSONCallbackFn?
    public var onEventJSON: MDSBleJSONCallbackFn?

    public init(startAdvertising: MDSBleStartAdvertisingFn? = nil,
                stopAdvertising: MDSBleVoidFn? = nil,
                startScanning: MDSBleStartScanningFn? = nil,
                stopScanning: MDSBleVoidFn? = nil,
                openLink: MDSBlePeerBoolFn? = nil,
                closeLink: MDSBlePeerVoidFn? = nil,
                writeFragment: MDSBleWriteFragmentFn? = nil,
                negotiatedMTU: MDSBleNegotiatedMTUFn? = nil,
                onOutputJSON: MDSBleJSONCallbackFn? = nil,
                onEventJSON: MDSBleJSONCallbackFn? = nil) {
        self.startAdvertising = startAdvertising
        self.stopAdvertising = stopAdvertising
        self.startScanning = startScanning
        self.stopScanning = stopScanning
        self.openLink = openLink
        self.closeLink = closeLink
        self.writeFragment = writeFragment
        self.negotiatedMTU = negotiatedMTU
        self.onOutputJSON = onOutputJSON
        self.onEventJSON = onEventJSON
    }
}

private final class CBridgeBluetoothDriver: MatchRoomBluetoothDriver {
    var adapterState: MatchRoomBluetoothAdapterState = .poweredOn
    let topology: MatchRoomBluetoothTopology
    let canActivelyDisconnectPeer: Bool

    private let vtable: MDSBleDriverVTable
    private let ctx: UnsafeMutableRawPointer?

    init(vtable: MDSBleDriverVTable, ctx: UnsafeMutableRawPointer?,
         topology: MatchRoomBluetoothTopology, canActivelyDisconnectPeer: Bool) {
        self.vtable = vtable
        self.ctx = ctx
        self.topology = topology
        self.canActivelyDisconnectPeer = canActivelyDisconnectPeer
    }

    func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool {
        guard let fn = vtable.startAdvertising, let metaData = try? meta.encode() else { return false }
        let uuidStr = serviceUUID.uuidString
        return uuidStr.withCString { cUUID in
            metaData.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress
                return fn(ctx, cUUID, ptr, metaData.count) != 0
            }
        }
    }

    func stopAdvertising() {
        vtable.stopAdvertising?(ctx)
    }

    func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        guard let fn = vtable.startScanning else { return false }
        return serviceUUID.uuidString.withCString { fn(ctx, $0) != 0 }
    }

    func stopScanning() {
        vtable.stopScanning?(ctx)
    }

    func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        guard let fn = vtable.openLink else { return false }
        return fn(ctx, peer.rawValue) != 0
    }

    func closeLink(_ peer: MatchRoomBluetoothPeerID) {
        vtable.closeLink?(ctx, peer.rawValue)
    }

    func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        guard let fn = vtable.writeFragment else { return .unavailable }
        let rc = fragment.withUnsafeBytes { raw -> Int32 in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress
            return fn(ctx, peer.rawValue, ptr, fragment.count)
        }
        switch rc {
        case 0: return .accepted
        case 1: return .backpressured
        default: return .unavailable
        }
    }

    func negotiatedMTU(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU {
        guard let fn = vtable.negotiatedMTU else { return .typicalDLE }
        let raw = Int(fn(ctx, peer.rawValue))
        return MatchRoomBluetoothMTU(writePayloadLimit: raw) ?? .minimumDegraded
    }

    func deliverOutputJSON(_ json: String) {
        guard let fn = vtable.onOutputJSON else { return }
        json.withCString { fn(ctx, $0) }
    }

    func deliverEventJSON(_ json: String) {
        guard let fn = vtable.onEventJSON else { return }
        json.withCString { fn(ctx, $0) }
    }
}

private final class ProtoHostBox {
    let lock = NSRecursiveLock()
    let driver: CBridgeBluetoothDriver
    let engine: MatchRoomBluetoothHostEngine

    init(vtable: MDSBleDriverVTable, ctx: UnsafeMutableRawPointer?,
         topology: MatchRoomBluetoothTopology, canActiveDisconnect: Bool, seed: UInt64) {
        let driver = CBridgeBluetoothDriver(vtable: vtable, ctx: ctx,
                                            topology: topology,
                                            canActivelyDisconnectPeer: canActiveDisconnect)
        let random: MatchRoomRandomSource = seed == 0
            ? .system
            : MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed))
        self.driver = driver
        self.engine = MatchRoomBluetoothHostEngine(driver: driver, random: random)
        self.engine.onOutput = { [weak driver] outputs in
            guard let driver else { return }
            for output in outputs {
                driver.deliverOutputJSON(encodeOutputJSON(output))
            }
        }
        self.engine.onEvent = { [weak driver] event in
            driver?.deliverEventJSON(encodeEventJSON(event))
        }
    }
}

private final class ProtoClientBox {
    let lock = NSRecursiveLock()
    let driver: CBridgeBluetoothDriver
    let engine: MatchRoomBluetoothClientEngine

    init(vtable: MDSBleDriverVTable, ctx: UnsafeMutableRawPointer?,
         topology: MatchRoomBluetoothTopology, seed: UInt64) {
        let driver = CBridgeBluetoothDriver(vtable: vtable, ctx: ctx,
                                            topology: topology,
                                            canActivelyDisconnectPeer: true)
        let random: MatchRoomRandomSource = seed == 0
            ? .system
            : MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed))
        self.driver = driver
        self.engine = MatchRoomBluetoothClientEngine(driver: driver, random: random)
        self.engine.onOutput = { [weak driver] outputs in
            guard let driver else { return }
            for output in outputs {
                driver.deliverOutputJSON(encodeOutputJSON(output))
            }
        }
        self.engine.onEvent = { [weak driver] event in
            driver?.deliverEventJSON(encodeEventJSON(event))
        }
    }
}

// MARK: - Helpers

private func decodeAdapterState(_ raw: UInt8) -> MatchRoomBluetoothAdapterState? {
    switch raw {
    case 0: return .poweredOn
    case 1: return .poweredOff
    case 2: return .unauthorized
    case 3: return .unsupported
    default: return nil
    }
}

private func decodeScanStopReason(_ raw: UInt8) -> MatchRoomBluetoothScanStopReason? {
    switch raw {
    case 0: return .restartBudgetExhausted
    case 1: return .abnormalStop
    default: return nil
    }
}

private func decodeAdvertisingFailReason(_ raw: UInt8) -> MatchRoomBluetoothAdvertisingFailReason? {
    switch raw {
    case 0: return .gattSetupFailed
    case 1: return .startAdvertisingFailed
    default: return nil
    }
}

private func allocateCString(_ text: String) -> UnsafeMutablePointer<CChar> {
    let utf8 = Array(text.utf8)
    let ptr = UnsafeMutablePointer<CChar>.allocate(capacity: utf8.count + 1)
    for (idx, byte) in utf8.enumerated() {
        ptr[idx] = CChar(bitPattern: byte)
    }
    ptr[utf8.count] = 0
    return ptr
}

private func copyCString(_ text: String, into out: UnsafeMutablePointer<CChar>?, capacity: Int) -> Int32 {
    guard let out, capacity > 0 else { return -1 }
    let utf8 = Array(text.utf8)
    guard utf8.count + 1 <= capacity else { return -2 }
    for (idx, byte) in utf8.enumerated() {
        out[idx] = CChar(bitPattern: byte)
    }
    out[utf8.count] = 0
    return Int32(utf8.count)
}

private func jsonEscape(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x08: out += "\\b"
        case 0x0C: out += "\\f"
        case 0x0A: out += "\\n"
        case 0x0D: out += "\\r"
        case 0x09: out += "\\t"
        case 0x00...0x1F:
            out += String(format: "\\u%04x", scalar.value)
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    out += "\""
    return out
}

private func encodeOutputJSON(_ output: MatchRoomOutput) -> String {
    switch output {
    case .disableAndAbort(let reason, let matchID):
        let mid = matchID.map { "\($0.rawValue)" } ?? "null"
        return "{\"kind\":\"disableAndAbort\",\"reason\":\(jsonEscape("\(reason)")),\"matchID\":\(mid)}"
    case .local(let event):
        switch event {
        case .joined(let id):
            return "{\"kind\":\"local\",\"event\":\"joined\",\"memberID\":\(id.rawValue)}"
        case .reattached:
            return "{\"kind\":\"local\",\"event\":\"reattached\"}"
        case .matchArmed(let id, let startIn):
            return "{\"kind\":\"local\",\"event\":\"matchArmed\",\"matchID\":\(id.rawValue),\"startIn\":\(startIn)}"
        case .matchStarted(let id):
            return "{\"kind\":\"local\",\"event\":\"matchStarted\",\"matchID\":\(id.rawValue)}"
        case .phaseChanged(let id, let phase):
            return "{\"kind\":\"local\",\"event\":\"phaseChanged\",\"matchID\":\(id.rawValue),\"phase\":\(jsonEscape("\(phase)"))}"
        case .startMissed(let id):
            return "{\"kind\":\"local\",\"event\":\"startMissed\",\"matchID\":\(id.rawValue)}"
        case .matchEnded(let id, let reason):
            return "{\"kind\":\"local\",\"event\":\"matchEnded\",\"matchID\":\(id.rawValue),\"reason\":\(jsonEscape("\(reason)"))}"
        case .rejected(let reason):
            return "{\"kind\":\"local\",\"event\":\"rejected\",\"reason\":\(jsonEscape("\(reason)"))}"
        case .joinFailed(let failure):
            return "{\"kind\":\"local\",\"event\":\"joinFailed\",\"detail\":\(jsonEscape("\(failure)"))}"
        case .hostLost:
            return "{\"kind\":\"local\",\"event\":\"hostLost\"}"
        case .roomEnded(let reason):
            return "{\"kind\":\"local\",\"event\":\"roomEnded\",\"reason\":\(jsonEscape("\(reason)"))}"
        case .frameRejected(let err):
            return "{\"kind\":\"local\",\"event\":\"frameRejected\",\"detail\":\(jsonEscape(err.description))}"
        }
    case .transmit:
        return "{\"kind\":\"transmit\"}"
    }
}

private func encodeEventJSON(_ event: MatchRoomBluetoothEngineEvent) -> String {
    switch event {
    case .advertisingStarted(let uuid):
        return "{\"event\":\"advertisingStarted\",\"uuid\":\(jsonEscape(uuid.uuidString))}"
    case .advertisingStopped:
        return "{\"event\":\"advertisingStopped\"}"
    case .advertisingFailed(let reason):
        return "{\"event\":\"advertisingFailed\",\"reason\":\(jsonEscape(reason.description))}"
    case .scanningStarted(let uuid):
        return "{\"event\":\"scanningStarted\",\"uuid\":\(jsonEscape(uuid.uuidString))}"
    case .scanningStopped:
        return "{\"event\":\"scanningStopped\"}"
    case .platformScanningStopped(let reason):
        return "{\"event\":\"platformScanningStopped\",\"reason\":\(jsonEscape(reason.description))}"
    case .peerDiscovered(let peer, let meta):
        return "{\"event\":\"peerDiscovered\",\"peerID\":\(peer.rawValue),\"name\":\(jsonEscape(meta.displayName)),\"topology\":\(meta.topology.rawValue)}"
    case .peerConnected(let peer):
        return "{\"event\":\"peerConnected\",\"peerID\":\(peer.rawValue)}"
    case .peerQueuedForHandshake(let peer):
        return "{\"event\":\"peerQueuedForHandshake\",\"peerID\":\(peer.rawValue)}"
    case .peerDropped(let peer, let reason):
        return "{\"event\":\"peerDropped\",\"peerID\":\(peer.rawValue),\"reason\":\(jsonEscape("\(reason)"))}"
    case .peerRevokedInSoftware(let peer):
        return "{\"event\":\"peerRevokedInSoftware\",\"peerID\":\(peer.rawValue)}"
    case .unicastUndeliverable:
        return "{\"event\":\"unicastUndeliverable\"}"
    case .linkUp(let peer):
        return "{\"event\":\"linkUp\",\"peerID\":\(peer.rawValue)}"
    case .linkDown(let reason):
        return "{\"event\":\"linkDown\",\"reason\":\(jsonEscape("\(reason)"))}"
    case .adapterStateChanged(let state):
        return "{\"event\":\"adapterStateChanged\",\"state\":\(jsonEscape("\(state)"))}"
    }
}

private func hostBox(_ ptr: OpaquePointer?) -> ProtoHostBox? {
    ptr.map { Unmanaged<ProtoHostBox>.fromOpaque(UnsafeRawPointer($0)).takeUnretainedValue() }
}

private func clientBox(_ ptr: OpaquePointer?) -> ProtoClientBox? {
    ptr.map { Unmanaged<ProtoClientBox>.fromOpaque(UnsafeRawPointer($0)).takeUnretainedValue() }
}

private func errorCode(_ error: MatchRoomBluetoothError) -> Int32 {
    switch error {
    case .bluetoothPoweredOff: return -10
    case .bluetoothUnauthorized: return -11
    case .bluetoothUnsupported: return -12
    case .invalidLimits: return -13
    case .invalidName: return -14
    case .advertisingFailed: return -15
    case .scanningFailed: return -16
    case .linkOpenFailed: return -17
    case .targetPeerMissing: return -18
    case .alreadyActive: return -19
    }
}

// MARK: - Pure Discovery & RoomMeta C ABI

@_cdecl("mds_ble_service_uuid")
public func mds_ble_service_uuid(_ roomCode: UnsafePointer<CChar>?,
                                 _ topologyRaw: UInt8,
                                 _ outUUID: UnsafeMutablePointer<CChar>?,
                                 _ outCap: Int) -> Int32 {
    guard let roomCode,
          let code = MatchRoomCode(String(cString: roomCode)),
          let topology = MatchRoomBluetoothTopology(rawValue: topologyRaw) else {
        return -1
    }
    let uuid = MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: topology)
    return copyCString(uuid.uuidString, into: outUUID, capacity: outCap)
}

@_cdecl("mds_ble_characteristic_uuid")
public func mds_ble_characteristic_uuid(_ kind: UInt8,
                                        _ outUUID: UnsafeMutablePointer<CChar>?,
                                        _ outCap: Int) -> Int32 {
    let uuid: MatchRoomBluetoothUUID
    switch kind {
    case 0: uuid = MatchRoomBluetoothDiscovery.roomMetaCharacteristicUUID
    case 1: uuid = MatchRoomBluetoothDiscovery.clientToHostCharacteristicUUID
    case 2: uuid = MatchRoomBluetoothDiscovery.hostToClientCharacteristicUUID
    default: return -1
    }
    return copyCString(uuid.uuidString, into: outUUID, capacity: outCap)
}

@_cdecl("mds_ble_encode_room_meta")
public func mds_ble_encode_room_meta(_ topologyRaw: UInt8,
                                     _ displayName: UnsafePointer<CChar>?,
                                     _ outBuf: UnsafeMutablePointer<UInt8>?,
                                     _ outCap: Int) -> Int32 {
    guard let displayName, let outBuf, outCap > 0,
          let topology = MatchRoomBluetoothTopology(rawValue: topologyRaw) else {
        return -1
    }
    let meta = MatchRoomBluetoothMeta(topology: topology, displayName: String(cString: displayName))
    guard let data = try? meta.encode() else { return -2 }
    guard data.count <= outCap else { return -3 }
    data.copyBytes(to: outBuf, count: data.count)
    return Int32(data.count)
}

@_cdecl("mds_ble_decode_room_meta")
public func mds_ble_decode_room_meta(_ data: UnsafePointer<UInt8>?,
                                     _ len: Int,
                                     _ outTopology: UnsafeMutablePointer<UInt8>?,
                                     _ outName: UnsafeMutablePointer<CChar>?,
                                     _ outNameCap: Int) -> Int32 {
    guard let data, len > 0, let outTopology else { return -1 }
    let bytes = Data(bytes: data, count: len)
    guard case .success(let meta) = MatchRoomBluetoothMeta.decode(bytes) else { return -2 }
    outTopology.pointee = meta.topology.rawValue
    return copyCString(meta.displayName, into: outName, capacity: outNameCap)
}

// MARK: - Host Engine C ABI

@_cdecl("mds_ble_host_new")
public func mds_ble_host_new(_ ctx: UnsafeMutableRawPointer?,
                             _ topologyRaw: UInt8,
                             _ canActiveDisconnect: UInt8,
                             _ seed: UInt64,
                             _ startAdvertising: MDSBleStartAdvertisingFn?,
                             _ stopAdvertising: MDSBleVoidFn?,
                             _ startScanning: MDSBleStartScanningFn?,
                             _ stopScanning: MDSBleVoidFn?,
                             _ openLink: MDSBlePeerBoolFn?,
                             _ closeLink: MDSBlePeerVoidFn?,
                             _ writeFragment: MDSBleWriteFragmentFn?,
                             _ negotiatedMTU: MDSBleNegotiatedMTUFn?,
                             _ onOutputJSON: MDSBleJSONCallbackFn?,
                             _ onEventJSON: MDSBleJSONCallbackFn?) -> OpaquePointer? {
    guard let topology = MatchRoomBluetoothTopology(rawValue: topologyRaw) else { return nil }
    let vtable = MDSBleDriverVTable(
        startAdvertising: startAdvertising,
        stopAdvertising: stopAdvertising,
        startScanning: startScanning,
        stopScanning: stopScanning,
        openLink: openLink,
        closeLink: closeLink,
        writeFragment: writeFragment,
        negotiatedMTU: negotiatedMTU,
        onOutputJSON: onOutputJSON,
        onEventJSON: onEventJSON
    )
    let box = ProtoHostBox(vtable: vtable, ctx: ctx,
                           topology: topology,
                           canActiveDisconnect: canActiveDisconnect != 0,
                           seed: seed)
    return OpaquePointer(Unmanaged.passRetained(box).toOpaque())
}

@_cdecl("mds_ble_host_free")
public func mds_ble_host_free(_ ptr: OpaquePointer?) {
    guard let ptr else { return }
    let box = Unmanaged<ProtoHostBox>.fromOpaque(UnsafeRawPointer(ptr)).takeRetainedValue()
    box.lock.lock()
    defer { box.lock.unlock() }
    if box.engine.host.isHosting {
        box.engine.closeRoom()
    }
}

@_cdecl("mds_ble_host_create_room")
public func mds_ble_host_create_room(_ ptr: OpaquePointer?,
                                     _ name: UnsafePointer<CChar>?,
                                     _ outCode: UnsafeMutablePointer<CChar>?,
                                     _ outCodeCap: Int) -> Int32 {
    guard let box = hostBox(ptr), let name else { return -1 }
    box.lock.lock()
    defer { box.lock.unlock() }
    switch box.engine.createRoom(name: String(cString: name)) {
    case .success(let code):
        if let outCode {
            let copied = copyCString(code.rawValue, into: outCode, capacity: outCodeCap)
            return copied >= 0 ? 0 : copied
        }
        return 0
    case .failure(let err):
        return errorCode(err)
    }
}

@_cdecl("mds_ble_host_set_ready")
public func mds_ble_host_set_ready(_ ptr: OpaquePointer?, _ ready: UInt8) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.setReady(ready != 0)
    return 0
}

@_cdecl("mds_ble_host_set_duration")
public func mds_ble_host_set_duration(_ ptr: OpaquePointer?, _ phaseRaw: UInt8, _ seconds: Int32) -> Int32 {
    guard let box = hostBox(ptr), let phase = MatchRoomPhase(rawValue: phaseRaw) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.setDuration(Int(seconds), for: phase)
    return 0
}

@_cdecl("mds_ble_host_start_match")
public func mds_ble_host_start_match(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.startMatch()
    return 0
}

@_cdecl("mds_ble_host_abort_match")
public func mds_ble_host_abort_match(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.abortMatch()
    return 0
}

@_cdecl("mds_ble_host_return_to_lobby")
public func mds_ble_host_return_to_lobby(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.returnToLobby()
    return 0
}

@_cdecl("mds_ble_host_close_room")
public func mds_ble_host_close_room(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.closeRoom()
    return 0
}

@_cdecl("mds_ble_host_step")
public func mds_ble_host_step(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.step()
    return 0
}

@_cdecl("mds_ble_host_on_discover")
public func mds_ble_host_on_discover(_ ptr: OpaquePointer?, _ peerID: UInt64,
                                     _ metaBytes: UnsafePointer<UInt8>?, _ metaLen: Int) -> Int32 {
    guard let box = hostBox(ptr), let metaBytes, metaLen > 0 else { return -1 }
    guard case .success(let meta) = MatchRoomBluetoothMeta.decode(Data(bytes: metaBytes, count: metaLen)) else {
        return -2
    }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidDiscoverPeer(MatchRoomBluetoothPeerID(rawValue: peerID), meta: meta)
    return 0
}

@_cdecl("mds_ble_host_on_connect")
public func mds_ble_host_on_connect(_ ptr: OpaquePointer?, _ peerID: UInt64) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidConnectPeer(MatchRoomBluetoothPeerID(rawValue: peerID))
    return 0
}

@_cdecl("mds_ble_host_on_disconnect")
public func mds_ble_host_on_disconnect(_ ptr: OpaquePointer?, _ peerID: UInt64) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidDisconnectPeer(MatchRoomBluetoothPeerID(rawValue: peerID))
    return 0
}

@_cdecl("mds_ble_host_on_fragment")
public func mds_ble_host_on_fragment(_ ptr: OpaquePointer?, _ peerID: UInt64,
                                     _ bytes: UnsafePointer<UInt8>?, _ len: Int) -> Int32 {
    guard let box = hostBox(ptr), let bytes, len >= 0 else { return -1 }
    let data = Data(bytes: bytes, count: len)
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidReceiveFragment(data, from: MatchRoomBluetoothPeerID(rawValue: peerID))
    return 0
}

@_cdecl("mds_ble_host_on_ready_to_write")
public func mds_ble_host_on_ready_to_write(_ ptr: OpaquePointer?, _ peerID: UInt64) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidBecomeReadyToWrite(to: MatchRoomBluetoothPeerID(rawValue: peerID))
    return 0
}

@_cdecl("mds_ble_host_on_adapter_state")
public func mds_ble_host_on_adapter_state(_ ptr: OpaquePointer?, _ stateRaw: UInt8) -> Int32 {
    guard let box = hostBox(ptr), let state = decodeAdapterState(stateRaw) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.driver.adapterState = state
    box.engine.driverDidChangeAdapterState(state)
    return 0
}

@_cdecl("mds_ble_host_on_scan_stopped")
public func mds_ble_host_on_scan_stopped(_ ptr: OpaquePointer?, _ reasonRaw: UInt8) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    guard let reason = decodeScanStopReason(reasonRaw) else { return -2 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidStopScanning(reason)
    return 0
}

@_cdecl("mds_ble_host_on_advertising_failed")
public func mds_ble_host_on_advertising_failed(_ ptr: OpaquePointer?, _ reasonRaw: UInt8) -> Int32 {
    guard let box = hostBox(ptr) else { return -1 }
    guard let reason = decodeAdvertisingFailReason(reasonRaw) else { return -2 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidFailAdvertising(reason)
    return 0
}

@_cdecl("mds_ble_host_status_json")
public func mds_ble_host_status_json(_ ptr: OpaquePointer?) -> UnsafeMutablePointer<CChar>? {
    guard let box = hostBox(ptr) else { return nil }
    box.lock.lock(); defer { box.lock.unlock() }
    let host = box.engine.host
    let code = host.roomCode.map { jsonEscape($0.rawValue) } ?? "null"
    let stateKind: String
    switch host.state {
    case .lobby: stateKind = "lobby"
    case .armed: stateKind = "armed"
    case .running: stateKind = "running"
    case .finished: stateKind = "finished"
    }
    let membersJSON = host.members.map { member in
        "{\"id\":\(member.id.rawValue),\"name\":\(jsonEscape(member.name)),\"station\":\(member.station.rawValue),\"isHost\":\(member.isHost),\"isReady\":\(member.isReady),\"isConnected\":\(member.isConnected)}"
    }.joined(separator: ",")
    let json = "{\"isHosting\":\(host.isHosting),\"roomCode\":\(code),\"revision\":\(host.revision),\"state\":\(jsonEscape(stateKind)),\"activePeers\":\(box.engine.activePeerIDs.count),\"scanning\":\(box.engine.scanningUUID != nil),\"advertising\":\(box.engine.advertisedUUID != nil),\"members\":[\(membersJSON)]}"
    return allocateCString(json)
}

// MARK: - Client Engine C ABI

@_cdecl("mds_ble_client_new")
public func mds_ble_client_new(_ ctx: UnsafeMutableRawPointer?,
                               _ topologyRaw: UInt8,
                               _ seed: UInt64,
                               _ startAdvertising: MDSBleStartAdvertisingFn?,
                               _ stopAdvertising: MDSBleVoidFn?,
                               _ startScanning: MDSBleStartScanningFn?,
                               _ stopScanning: MDSBleVoidFn?,
                               _ openLink: MDSBlePeerBoolFn?,
                               _ closeLink: MDSBlePeerVoidFn?,
                               _ writeFragment: MDSBleWriteFragmentFn?,
                               _ negotiatedMTU: MDSBleNegotiatedMTUFn?,
                               _ onOutputJSON: MDSBleJSONCallbackFn?,
                               _ onEventJSON: MDSBleJSONCallbackFn?) -> OpaquePointer? {
    guard let topology = MatchRoomBluetoothTopology(rawValue: topologyRaw) else { return nil }
    let vtable = MDSBleDriverVTable(
        startAdvertising: startAdvertising,
        stopAdvertising: stopAdvertising,
        startScanning: startScanning,
        stopScanning: stopScanning,
        openLink: openLink,
        closeLink: closeLink,
        writeFragment: writeFragment,
        negotiatedMTU: negotiatedMTU,
        onOutputJSON: onOutputJSON,
        onEventJSON: onEventJSON
    )
    let box = ProtoClientBox(vtable: vtable, ctx: ctx, topology: topology, seed: seed)
    return OpaquePointer(Unmanaged.passRetained(box).toOpaque())
}

@_cdecl("mds_ble_client_free")
public func mds_ble_client_free(_ ptr: OpaquePointer?) {
    guard let ptr else { return }
    let box = Unmanaged<ProtoClientBox>.fromOpaque(UnsafeRawPointer(ptr)).takeRetainedValue()
    box.lock.lock()
    defer { box.lock.unlock() }
    if box.engine.client.stage != .entry {
        box.engine.leave()
    }
}

@_cdecl("mds_ble_client_start_discovery")
public func mds_ble_client_start_discovery(_ ptr: OpaquePointer?,
                                           _ roomCode: UnsafePointer<CChar>?,
                                           _ displayName: UnsafePointer<CChar>?) -> Int32 {
    guard let box = clientBox(ptr), let roomCode,
          let code = MatchRoomCode(String(cString: roomCode)) else { return -1 }
    let label = displayName.map { String(cString: $0) }
    box.lock.lock(); defer { box.lock.unlock() }
    switch box.engine.startDiscovery(code: code, displayName: label) {
    case .success: return 0
    case .failure(let err): return errorCode(err)
    }
}

@_cdecl("mds_ble_client_stop_discovery")
public func mds_ble_client_stop_discovery(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.stopDiscovery()
    return 0
}

@_cdecl("mds_ble_client_join")
public func mds_ble_client_join(_ ptr: OpaquePointer?,
                                _ roomCode: UnsafePointer<CChar>?,
                                _ name: UnsafePointer<CChar>?,
                                _ targetPeerID: UInt64) -> Int32 {
    guard let box = clientBox(ptr), let roomCode, let name,
          let code = MatchRoomCode(String(cString: roomCode)) else { return -1 }
    let peer = targetPeerID == 0 ? nil : MatchRoomBluetoothPeerID(rawValue: targetPeerID)
    box.lock.lock(); defer { box.lock.unlock() }
    switch box.engine.join(code: code, name: String(cString: name), targetPeer: peer) {
    case .success: return 0
    case .failure(let err): return errorCode(err)
    }
}

@_cdecl("mds_ble_client_set_ready")
public func mds_ble_client_set_ready(_ ptr: OpaquePointer?, _ ready: UInt8) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.setReady(ready != 0)
    return 0
}

@_cdecl("mds_ble_client_leave")
public func mds_ble_client_leave(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.leave()
    return 0
}

@_cdecl("mds_ble_client_attempt_reconnect")
public func mds_ble_client_attempt_reconnect(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    return box.engine.attemptReconnect() ? 1 : 0
}

@_cdecl("mds_ble_client_step")
public func mds_ble_client_step(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.step()
    return 0
}

@_cdecl("mds_ble_client_on_discover")
public func mds_ble_client_on_discover(_ ptr: OpaquePointer?, _ peerID: UInt64,
                                       _ metaBytes: UnsafePointer<UInt8>?, _ metaLen: Int) -> Int32 {
    guard let box = clientBox(ptr), let metaBytes, metaLen > 0 else { return -1 }
    guard case .success(let meta) = MatchRoomBluetoothMeta.decode(Data(bytes: metaBytes, count: metaLen)) else {
        return -2
    }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidDiscoverHost(MatchRoomBluetoothPeerID(rawValue: peerID), meta: meta)
    return 0
}

@_cdecl("mds_ble_client_on_connect")
public func mds_ble_client_on_connect(_ ptr: OpaquePointer?, _ peerID: UInt64) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidConnectLink(MatchRoomBluetoothPeerID(rawValue: peerID))
    return 0
}

/// `peerID` 为断开的对端编号；传 0 表示未指定对端（兼容只报断链事件的后端）。
@_cdecl("mds_ble_client_on_disconnect")
public func mds_ble_client_on_disconnect(_ ptr: OpaquePointer?, _ peerID: UInt64, _ reasonCode: UInt8) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    let reason: MatchRoomBluetoothClientDropReason = reasonCode == 1 ? .explicitDisconnect : .peerDisconnected
    let peer = peerID == 0 ? nil : MatchRoomBluetoothPeerID(rawValue: peerID)
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidDisconnectLink(peer: peer, reason: reason)
    return 0
}

@_cdecl("mds_ble_client_on_fragment")
public func mds_ble_client_on_fragment(_ ptr: OpaquePointer?, _ peerID: UInt64,
                                       _ bytes: UnsafePointer<UInt8>?, _ len: Int) -> Int32 {
    guard let box = clientBox(ptr), let bytes, len >= 0 else { return -1 }
    let data = Data(bytes: bytes, count: len)
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidReceiveFragment(data, from: MatchRoomBluetoothPeerID(rawValue: peerID))
    return 0
}

@_cdecl("mds_ble_client_on_ready_to_write")
public func mds_ble_client_on_ready_to_write(_ ptr: OpaquePointer?) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidBecomeReadyToWrite()
    return 0
}

@_cdecl("mds_ble_client_on_adapter_state")
public func mds_ble_client_on_adapter_state(_ ptr: OpaquePointer?, _ stateRaw: UInt8) -> Int32 {
    guard let box = clientBox(ptr), let state = decodeAdapterState(stateRaw) else { return -1 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.driver.adapterState = state
    box.engine.driverDidChangeAdapterState(state)
    return 0
}

@_cdecl("mds_ble_client_on_scan_stopped")
public func mds_ble_client_on_scan_stopped(_ ptr: OpaquePointer?, _ reasonRaw: UInt8) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    guard let reason = decodeScanStopReason(reasonRaw) else { return -2 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidStopScanning(reason)
    return 0
}

@_cdecl("mds_ble_client_on_advertising_failed")
public func mds_ble_client_on_advertising_failed(_ ptr: OpaquePointer?, _ reasonRaw: UInt8) -> Int32 {
    guard let box = clientBox(ptr) else { return -1 }
    guard let reason = decodeAdvertisingFailReason(reasonRaw) else { return -2 }
    box.lock.lock(); defer { box.lock.unlock() }
    box.engine.driverDidFailAdvertising(reason)
    return 0
}

@_cdecl("mds_ble_client_status_json")
public func mds_ble_client_status_json(_ ptr: OpaquePointer?) -> UnsafeMutablePointer<CChar>? {
    guard let box = clientBox(ptr) else { return nil }
    box.lock.lock(); defer { box.lock.unlock() }
    let client = box.engine.client
    let stageStr: String
    switch client.stage {
    case .entry: stageStr = "entry"
    case .joining: stageStr = "joining"
    case .rejoining: stageStr = "rejoining"
    case .inRoom: stageStr = "inRoom"
    case .hostLost: stageStr = "hostLost"
    }
    let memberStr = client.memberID.map { "\($0.rawValue)" } ?? "null"
    let revStr = client.revision.map { "\($0)" } ?? "null"
    let phaseStr = client.currentPhase.map { jsonEscape("\($0)") } ?? "null"
    let json = "{\"stage\":\(jsonEscape(stageStr)),\"memberID\":\(memberStr),\"revision\":\(revStr),\"isReady\":\(client.isReady),\"isParticipating\":\(client.isParticipating),\"phase\":\(phaseStr),\"scanning\":\(box.engine.scanningUUID != nil),\"advertising\":\(box.engine.advertisedUUID != nil),\"hits\":\(box.engine.discoveredHits.count)}"
    return allocateCString(json)
}

@_cdecl("mds_ble_free_string")
public func mds_ble_free_string(_ s: UnsafeMutablePointer<CChar>?) {
    s?.deallocate()
}
