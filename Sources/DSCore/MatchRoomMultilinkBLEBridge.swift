import Foundation

// MARK: - MSRM v2 P3 显式门控实验性 BLE 链路桥（对接 DSCoreBluetoothProtoFFI / crates/mds-ble 契约）
//
// 边界声明：
//   - 仅 import Foundation，零平台蓝牙框架（CoreBluetooth / zbus / WinRT）、零机器人控制、零安全门符号；
//   - 默认门控严格为 `.productionDisabled`（fail-closed），仅显式传入 `.experimentalBridgeOptIn` 才可构建；
//   - 适配器断电 / 撤权 / 断链仅清理 BLE 路径，绝不伪造急停事件，也不阻塞健康以太网 / Wi-Fi 路径；
//   - 仅覆盖软件契约与仿真/桥接层，不宣称物理 Windows BLE（#552）或真机安全已通过验证。

/// 实验性 BLE 桥接层的诚实能力边界声明（与 `crates/mds-ble` 保持一致）。
public struct MatchRoomMultilinkBLEPrototypeBoundary: Sendable, Hashable {
    public let prototypeOnly: Bool
    public let hardwareVerified: Bool
    public let physicalWindowsBLE552Verified: Bool
    public let realRobotSafetyVerified: Bool

    public static let experimental = MatchRoomMultilinkBLEPrototypeBoundary(
        prototypeOnly: true,
        hardwareVerified: false,
        physicalWindowsBLE552Verified: false,
        realRobotSafetyVerified: false
    )
}

/// MSRM v2 帧在 BLE 出站调度中的传输优先级（与 `crates/mds-ble/src/msrm_v2.rs` `FramePriority` 一致）。
public enum MatchRoomMultilinkBLEFramePriority: Int, Comparable, Hashable, Sendable {
    /// 非关键批量数据（`.log`、`.diagnostic`）：反压时允许丢弃，不得挤占急停与关键帧。
    case bulk = 0
    /// 关键控制 / 心跳 / 状态快照帧。
    case critical = 1
    /// 全场急停事件：始终抢占队首，优先于排队中的关键帧与批量帧。
    case emergency = 2

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static func of(_ frame: MatchRoomMultilinkProtocol.Frame) -> Self {
        switch frame {
        case .emergency:
            return .emergency
        case .ordinary(let message):
            return message.kind.isCritical ? .critical : .bulk
        }
    }
}

/// `DSCoreBluetoothProtoFFI`（`mds_ble_proto_ffi.h`）与 `crates/mds-ble` 的数值契约映射与 MTU 钳制。
public enum MatchRoomMultilinkBLEFFIContract {
    public static let topologyHostPeripheral: UInt8 = 0
    public static let topologyHostCentral: UInt8 = 1

    public static let adapterPoweredOn: UInt8 = 0
    public static let adapterPoweredOff: UInt8 = 1
    public static let adapterUnauthorized: UInt8 = 2
    public static let adapterUnsupported: UInt8 = 3

    public static let writeAccepted: Int32 = 0
    public static let writeBackpressured: Int32 = 1
    public static let writeUnavailable: Int32 = 2

    public static let characteristicRoomMeta: UInt8 = 0
    public static let characteristicClientToHost: UInt8 = 1
    public static let characteristicHostToClient: UInt8 = 2

    public static let scanStopRestartBudgetExhausted: UInt8 = 0
    public static let scanStopAbnormal: UInt8 = 1

    public static let advertisingFailGattSetup: UInt8 = 0
    public static let advertisingFailStartAdvertising: UInt8 = 1

    public static let boundedBLEPayloadMTU = 185

    public static func decodeTopology(_ raw: UInt8) -> MatchRoomBluetoothTopology? {
        switch raw {
        case topologyHostPeripheral: return .hostPeripheral
        case topologyHostCentral: return .hostCentral
        default: return nil
        }
    }

    public static func encodeTopology(_ topology: MatchRoomBluetoothTopology) -> UInt8 {
        switch topology {
        case .hostPeripheral: return topologyHostPeripheral
        case .hostCentral: return topologyHostCentral
        }
    }

    public static func decodeAdapterState(_ raw: UInt8) -> MatchRoomBluetoothAdapterState? {
        switch raw {
        case adapterPoweredOn: return .poweredOn
        case adapterPoweredOff: return .poweredOff
        case adapterUnauthorized: return .unauthorized
        case adapterUnsupported: return .unsupported
        default: return nil
        }
    }

    public static func encodeAdapterState(_ state: MatchRoomBluetoothAdapterState) -> UInt8 {
        switch state {
        case .poweredOn: return adapterPoweredOn
        case .poweredOff: return adapterPoweredOff
        case .unauthorized: return adapterUnauthorized
        case .unsupported: return adapterUnsupported
        }
    }

    /// 未知或负值写结果按 fail-closed 映射为 `.unavailable`（与 `BluetoothProtoCABI.swift` 一致）。
    public static func decodeWriteResult(_ raw: Int32) -> MatchRoomBluetoothWriteResult {
        switch raw {
        case writeAccepted: return .accepted
        case writeBackpressured: return .backpressured
        default: return .unavailable
        }
    }

    public static func encodeWriteResult(_ result: MatchRoomBluetoothWriteResult) -> Int32 {
        switch result {
        case .accepted: return writeAccepted
        case .backpressured: return writeBackpressured
        case .unavailable: return writeUnavailable
        }
    }

    public static func decodeScanStopReason(_ raw: UInt8) -> MatchRoomBluetoothScanStopReason? {
        switch raw {
        case scanStopRestartBudgetExhausted: return .restartBudgetExhausted
        case scanStopAbnormal: return .abnormalStop
        default: return nil
        }
    }

    public static func decodeAdvertisingFailReason(_ raw: UInt8) -> MatchRoomBluetoothAdvertisingFailReason? {
        switch raw {
        case advertisingFailGattSetup: return .gattSetupFailed
        case advertisingFailStartAdvertising: return .startAdvertisingFailed
        default: return nil
        }
    }

    public static func characteristicUUID(for kind: UInt8) -> MatchRoomBluetoothUUID? {
        switch kind {
        case characteristicRoomMeta: return MatchRoomBluetoothDiscovery.roomMetaCharacteristicUUID
        case characteristicClientToHost: return MatchRoomBluetoothDiscovery.clientToHostCharacteristicUUID
        case characteristicHostToClient: return MatchRoomBluetoothDiscovery.hostToClientCharacteristicUUID
        default: return nil
        }
    }

    /// 将原始 ATT MTU（如 23..517B）按 ATT 3 字节头开销钳制到安全 GATT 载荷上限 `20...512B`。
    public static func clampATTMtuToPayload(_ attMTU: Int) -> MatchRoomBluetoothMTU {
        let payload = max(0, attMTU - 3)
        return clampPayloadLimit(payload)
    }

    /// 将预计算的 GATT 写 / Notify 有效载荷上限钳制到 `20...512B`。
    public static func clampPayloadLimit(_ payload: Int) -> MatchRoomBluetoothMTU {
        let clamped = min(max(payload, MatchRoomBluetoothMTU.minWritePayload),
                          MatchRoomBluetoothMTU.maxSafeWritePayload)
        return MatchRoomBluetoothMTU(writePayloadLimit: clamped) ?? .minimumDegraded
    }
}

/// 对齐 `DSCoreBluetoothProtoFFI` / `BlePlatformBackend` 的抽象 BLE 链路驱动接口。
public protocol MatchRoomMultilinkBLELinkDriver: AnyObject {
    var adapterState: MatchRoomBluetoothAdapterState { get }
    var topology: MatchRoomBluetoothTopology { get }
    var canActivelyDisconnectPeer: Bool { get }

    func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, metaPayload: Data) -> Bool
    func stopAdvertising()
    func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool
    func stopScanning()
    func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool
    func closeLink(_ peer: MatchRoomBluetoothPeerID)
    func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult
    func negotiatedPayloadLimit(for peer: MatchRoomBluetoothPeerID) -> Int
}

/// 对齐 `mds_ble_proto_ffi.h` 原始数值签名的 Swift 回调表，便于接入 Rust/C FFI 后端或确定性测试替身。
public struct MatchRoomMultilinkBLEFFIVTable: @unchecked Sendable {
    public var adapterStateCode: () -> UInt8
    public var startAdvertising: (String, Data) -> UInt8
    public var stopAdvertising: () -> Void
    public var startScanning: (String) -> UInt8
    public var stopScanning: () -> Void
    public var openLink: (UInt64) -> UInt8
    public var closeLink: (UInt64) -> Void
    public var writeFragment: (UInt64, Data) -> Int32
    public var negotiatedMTUPayload: (UInt64) -> Int32

    public init(adapterStateCode: @escaping () -> UInt8 = { MatchRoomMultilinkBLEFFIContract.adapterPoweredOn },
                startAdvertising: @escaping (String, Data) -> UInt8 = { _, _ in 1 },
                stopAdvertising: @escaping () -> Void = {},
                startScanning: @escaping (String) -> UInt8 = { _ in 1 },
                stopScanning: @escaping () -> Void = {},
                openLink: @escaping (UInt64) -> UInt8 = { _ in 1 },
                closeLink: @escaping (UInt64) -> Void = { _ in },
                writeFragment: @escaping (UInt64, Data) -> Int32 = { _, _ in MatchRoomMultilinkBLEFFIContract.writeUnavailable },
                negotiatedMTUPayload: @escaping (UInt64) -> Int32 = { _ in Int32(MatchRoomMultilinkBLEFFIContract.boundedBLEPayloadMTU) }) {
        self.adapterStateCode = adapterStateCode
        self.startAdvertising = startAdvertising
        self.stopAdvertising = stopAdvertising
        self.startScanning = startScanning
        self.stopScanning = stopScanning
        self.openLink = openLink
        self.closeLink = closeLink
        self.writeFragment = writeFragment
        self.negotiatedMTUPayload = negotiatedMTUPayload
    }
}

/// 将 `MatchRoomMultilinkBLEFFIVTable` 包装为 `MatchRoomMultilinkBLELinkDriver`，未知原始码一律 fail-closed。
public final class MatchRoomMultilinkBLEFFIVTableDriver: MatchRoomMultilinkBLELinkDriver, @unchecked Sendable {
    public let topology: MatchRoomBluetoothTopology
    public let canActivelyDisconnectPeer: Bool
    private let vtable: MatchRoomMultilinkBLEFFIVTable

    public var adapterState: MatchRoomBluetoothAdapterState {
        MatchRoomMultilinkBLEFFIContract.decodeAdapterState(vtable.adapterStateCode()) ?? .unsupported
    }

    public init(topology: MatchRoomBluetoothTopology,
                canActivelyDisconnectPeer: Bool = true,
                vtable: MatchRoomMultilinkBLEFFIVTable) {
        self.topology = topology
        self.canActivelyDisconnectPeer = canActivelyDisconnectPeer
        self.vtable = vtable
    }

    public func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, metaPayload: Data) -> Bool {
        vtable.startAdvertising(serviceUUID.uuidString, metaPayload) != 0
    }

    public func stopAdvertising() {
        vtable.stopAdvertising()
    }

    public func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        vtable.startScanning(serviceUUID.uuidString) != 0
    }

    public func stopScanning() {
        vtable.stopScanning()
    }

    public func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        vtable.openLink(peer.rawValue) != 0
    }

    public func closeLink(_ peer: MatchRoomBluetoothPeerID) {
        vtable.closeLink(peer.rawValue)
    }

    public func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        MatchRoomMultilinkBLEFFIContract.decodeWriteResult(vtable.writeFragment(peer.rawValue, fragment))
    }

    public func negotiatedPayloadLimit(for peer: MatchRoomBluetoothPeerID) -> Int {
        Int(vtable.negotiatedMTUPayload(peer.rawValue))
    }
}

/// 将 `MatchRoomMultilinkBLELinkDriver` 适配为既有 `MatchRoomBluetoothDriver`，供 `MatchRoomBluetoothMultilinkConnection` 复用。
public final class MatchRoomMultilinkBLEDriverAdapter: MatchRoomBluetoothDriver, @unchecked Sendable {
    private let linkDriver: any MatchRoomMultilinkBLELinkDriver

    public var adapterState: MatchRoomBluetoothAdapterState { linkDriver.adapterState }
    public var topology: MatchRoomBluetoothTopology { linkDriver.topology }
    public var canActivelyDisconnectPeer: Bool { linkDriver.canActivelyDisconnectPeer }

    public init(linkDriver: any MatchRoomMultilinkBLELinkDriver) {
        self.linkDriver = linkDriver
    }

    public func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool {
        guard let payload = try? meta.encode() else { return false }
        return linkDriver.startAdvertising(serviceUUID: serviceUUID, metaPayload: payload)
    }

    public func stopAdvertising() {
        linkDriver.stopAdvertising()
    }

    public func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        linkDriver.startScanning(serviceUUID: serviceUUID)
    }

    public func stopScanning() {
        linkDriver.stopScanning()
    }

    public func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        linkDriver.openLink(to: peer)
    }

    public func closeLink(_ peer: MatchRoomBluetoothPeerID) {
        linkDriver.closeLink(peer)
    }

    public func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        linkDriver.writeFragment(fragment, to: peer)
    }

    public func negotiatedMTU(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU {
        MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(linkDriver.negotiatedPayloadLimit(for: peer))
    }
}

/// 每链路与全局有界资源护栏（对齐 `crates/mds-ble/src/relay.rs` `RelayLimits`，原型暂定值，非生产期限）。
public struct MatchRoomMultilinkBLEBridgeLimits: Sendable, Hashable {
    public var maxPeers: Int = 6
    public var maxEmergencyFrames: Int = 16
    public var maxCriticalFrames: Int = 32
    public var maxBulkFrames: Int = 32
    public var maxTotalQueuedBytes: Int = 32 * 1024
    /// 专供急停帧的保留字节，防止批量帧或关键帧耗尽出站缓冲。
    public var emergencyReserveBytes: Int = 4 * 1024
    public var sendStallTimeout: TimeInterval = 2.0
    public var reassemblyTimeout: TimeInterval = MatchRoomBluetoothSAR.defaultReassemblyTimeout
    public var handshakeTimeout: TimeInterval = 6.0
    public var defaultPayloadLimit: Int = MatchRoomMultilinkBLEFFIContract.boundedBLEPayloadMTU
    public var maxSeenIncidents: Int = 256
    public var maxSeenOrdinaryKeys: Int = 1024

    public init() {}

    public var isValid: Bool {
        maxPeers > 0
            && maxEmergencyFrames > 0
            && maxCriticalFrames > 0
            && maxBulkFrames > 0
            && maxTotalQueuedBytes >= MatchRoomMultilinkProtocol.maxFrameSize * 2
            && emergencyReserveBytes >= 512
            && emergencyReserveBytes < maxTotalQueuedBytes
            && sendStallTimeout.isFinite && sendStallTimeout > 0
            && reassemblyTimeout.isFinite && reassemblyTimeout > 0
            && handshakeTimeout.isFinite && handshakeTimeout > 0
            && (MatchRoomBluetoothMTU.minWritePayload...MatchRoomBluetoothMTU.maxSafeWritePayload)
                .contains(defaultPayloadLimit)
            && maxSeenIncidents > 0
            && maxSeenOrdinaryKeys > 0
    }
}

/// 每对端链路统计（对齐 `crates/mds-ble/src/relay.rs` `LinkStats`）。
public struct MatchRoomMultilinkBLELinkStats: Sendable, Hashable {
    public var generation: UInt64 = 0
    public var currentMTU: Int = 0
    public var framesEnqueuedEmergency: UInt64 = 0
    public var framesEnqueuedCritical: UInt64 = 0
    public var framesEnqueuedBulk: UInt64 = 0
    public var framesTransmittedEmergency: UInt64 = 0
    public var framesTransmittedCritical: UInt64 = 0
    public var framesTransmittedBulk: UInt64 = 0
    public var framesReceivedEmergency: UInt64 = 0
    public var framesReceivedOrdinary: UInt64 = 0
    public var fragmentsTX: UInt64 = 0
    public var fragmentsRX: UInt64 = 0
    public var bytesTX: UInt64 = 0
    public var bytesRX: UInt64 = 0
    public var backpressureEvents: UInt64 = 0
    public var bulkDroppedBackpressure: UInt64 = 0
    public var bulkEvictedForCritical: UInt64 = 0
    public var bulkEvictedForEmergency: UInt64 = 0
    public var criticalEvictedForEmergency: UInt64 = 0
    public var criticalDroppedOverflow: UInt64 = 0
    public var emergencyDroppedOverflow: UInt64 = 0
    public var peakQueuedBytes: Int = 0
    public var mtuShrinkEvents: UInt64 = 0
    public var stallDrops: UInt64 = 0
    public var faultDrops: UInt64 = 0
    public var disconnects: UInt64 = 0
    public var reconnects: UInt64 = 0

    public init() {}
}

public enum MatchRoomMultilinkBLEEnqueueOutcome: Sendable, Hashable {
    case enqueued
    case bulkDroppedBackpressure
    case criticalOverflow
    case emergencyQueueFull
}

public enum MatchRoomMultilinkBLEPeerDropReason: Sendable, Hashable, CustomStringConvertible {
    case peerDisconnected
    case adapterUnavailable(MatchRoomBluetoothAdapterState)
    case writeUnavailable
    case sendStalled
    case handshakeTimedOut
    case criticalQueueOverflow
    case mtuExceededInFlight(chunkLength: Int, currentMTU: Int)
    case sarError(MatchRoomBluetoothSARError)
    case decodeError(MatchRoomDecodeError)
    case protocolConflict
    case replaced
    case stopped

    public var description: String {
        switch self {
        case .peerDisconnected: return "peerDisconnected"
        case .adapterUnavailable(let state): return "adapterUnavailable(\(state))"
        case .writeUnavailable: return "writeUnavailable"
        case .sendStalled: return "sendStalled"
        case .handshakeTimedOut: return "handshakeTimedOut"
        case .criticalQueueOverflow: return "criticalQueueOverflow"
        case .mtuExceededInFlight(let chunkLength, let currentMTU):
            return "mtuExceededInFlight(\(chunkLength)>\(currentMTU))"
        case .sarError(let error): return "sarError(\(error))"
        case .decodeError(let error): return "decodeError(\(error))"
        case .protocolConflict: return "protocolConflict"
        case .replaced: return "replaced"
        case .stopped: return "stopped"
        }
    }
}

public enum MatchRoomMultilinkBLEBridgeError: Error, Sendable, Hashable {
    case productionGateClosed
    case adapterUnavailable
    case invalidLimits
    case maxPeersReached
    case peerNotConnected(MatchRoomBluetoothPeerID)
    case encodeFailed(MatchRoomEncodeError)
    case decodeFailed(MatchRoomDecodeError)
    case stopped
}

public enum MatchRoomMultilinkBLEBridgeEvent: Sendable, Hashable {
    case advertisingStarted(MatchRoomBluetoothUUID)
    case advertisingStopped
    case advertisingFailed(MatchRoomBluetoothAdvertisingFailReason)
    case scanningStarted(MatchRoomBluetoothUUID)
    case scanningStopped
    case platformScanningStopped(MatchRoomBluetoothScanStopReason)
    case peerDiscovered(peerID: MatchRoomBluetoothPeerID, meta: MatchRoomMultilinkBluetoothMeta)
    case peerConnected(peerID: MatchRoomBluetoothPeerID, generation: UInt64, mtu: Int)
    case peerDropped(peerID: MatchRoomBluetoothPeerID, generation: UInt64, reason: MatchRoomMultilinkBLEPeerDropReason)
    case backpressureObserved(peerID: MatchRoomBluetoothPeerID)
    case mtuUpdated(peerID: MatchRoomBluetoothPeerID, oldMTU: Int, newMTU: Int)
    case emergencyReceived(peerID: MatchRoomBluetoothPeerID, incident: MatchRoomMultilinkProtocol.Incident, duplicate: Bool)
    case ordinaryFrameReceived(peerID: MatchRoomBluetoothPeerID, message: MatchRoomMultilinkProtocol.Message, duplicate: Bool)
    case protocolConflict(peerID: MatchRoomBluetoothPeerID, key: MatchRoomMultilinkProtocol.MessageKey)
    case adapterStateChanged(MatchRoomBluetoothAdapterState)
}

// MARK: - 有界优先级出站队列与去重表

private struct BridgeQueuedFrame {
    let priority: MatchRoomMultilinkBLEFramePriority
    let data: Data
    let enqueuedAt: TimeInterval
    let completion: ((MatchRoomMultilinkWriteOutcome) -> Void)?
}

private struct BridgeInFlightFrame {
    let priority: MatchRoomMultilinkBLEFramePriority
    let frameBytes: Int
    let enqueuedAt: TimeInterval
    let fragments: [Data]
    var nextIndex: Int
    let completion: ((MatchRoomMultilinkWriteOutcome) -> Void)?
}

private struct BridgePeerOutbox {
    private var emergency: [BridgeQueuedFrame] = []
    private var critical: [BridgeQueuedFrame] = []
    private var bulk: [BridgeQueuedFrame] = []
    private var queuedBytes = 0
    private var inFlight: BridgeInFlightFrame?
    private var fragmenter = MatchRoomBluetoothFragmenter()
    var waitingWriteReady = false
    var driverCallInFlight = false
    var writeToken: UInt64 = 0
    var readyToken: UInt64 = 0

    var totalQueuedBytes: Int {
        queuedBytes + (inFlight?.frameBytes ?? 0)
    }

    var totalQueuedFrames: Int {
        emergency.count + critical.count + bulk.count + (inFlight == nil ? 0 : 1)
    }

    var oldestEnqueuedAt: TimeInterval? {
        var oldest = inFlight?.enqueuedAt
        for candidate in [emergency.first?.enqueuedAt, critical.first?.enqueuedAt, bulk.first?.enqueuedAt].compactMap({ $0 }) {
            oldest = oldest.map { min($0, candidate) } ?? candidate
        }
        return oldest
    }

    func isStalled(at now: TimeInterval, timeout: TimeInterval) -> Bool {
        guard let oldest = oldestEnqueuedAt, now.isFinite else { return false }
        return now - oldest >= timeout
    }

    mutating func markWriteReady() {
        readyToken = writeToken
        waitingWriteReady = false
    }

    mutating func enqueue(priority: MatchRoomMultilinkBLEFramePriority,
                          data: Data,
                          at now: TimeInterval,
                          limits: MatchRoomMultilinkBLEBridgeLimits,
                          stats: inout MatchRoomMultilinkBLELinkStats,
                          completion: ((MatchRoomMultilinkWriteOutcome) -> Void)?)
        -> (outcome: MatchRoomMultilinkBLEEnqueueOutcome, evictedCompletions: [(MatchRoomMultilinkWriteOutcome) -> Void]) {
        let frameLen = data.count
        let nonEmergencyCap = max(0, limits.maxTotalQueuedBytes - limits.emergencyReserveBytes)
        var evictedCompletions: [(MatchRoomMultilinkWriteOutcome) -> Void] = []

        switch priority {
        case .bulk:
            if bulk.count >= limits.maxBulkFrames || totalQueuedBytes + frameLen > nonEmergencyCap {
                stats.bulkDroppedBackpressure &+= 1
                return (.bulkDroppedBackpressure, evictedCompletions)
            }
            queuedBytes += frameLen
            bulk.append(BridgeQueuedFrame(priority: priority, data: data, enqueuedAt: now, completion: completion))
            stats.framesEnqueuedBulk &+= 1

        case .critical:
            while totalQueuedBytes + frameLen > nonEmergencyCap, !bulk.isEmpty {
                let evicted = bulk.removeLast()
                queuedBytes = max(0, queuedBytes - evicted.data.count)
                stats.bulkEvictedForCritical &+= 1
                if let cb = evicted.completion { evictedCompletions.append(cb) }
            }
            if critical.count >= limits.maxCriticalFrames || totalQueuedBytes + frameLen > nonEmergencyCap {
                stats.criticalDroppedOverflow &+= 1
                return (.criticalOverflow, evictedCompletions)
            }
            queuedBytes += frameLen
            critical.append(BridgeQueuedFrame(priority: priority, data: data, enqueuedAt: now, completion: completion))
            stats.framesEnqueuedCritical &+= 1

        case .emergency:
            while totalQueuedBytes + frameLen > limits.maxTotalQueuedBytes {
                if !bulk.isEmpty {
                    let evicted = bulk.removeLast()
                    queuedBytes = max(0, queuedBytes - evicted.data.count)
                    stats.bulkEvictedForEmergency &+= 1
                    if let cb = evicted.completion { evictedCompletions.append(cb) }
                } else if !critical.isEmpty {
                    let evicted = critical.removeLast()
                    queuedBytes = max(0, queuedBytes - evicted.data.count)
                    stats.criticalEvictedForEmergency &+= 1
                    if let cb = evicted.completion { evictedCompletions.append(cb) }
                } else {
                    break
                }
            }
            if emergency.count >= limits.maxEmergencyFrames || totalQueuedBytes + frameLen > limits.maxTotalQueuedBytes {
                stats.emergencyDroppedOverflow &+= 1
                return (.emergencyQueueFull, evictedCompletions)
            }
            queuedBytes += frameLen
            emergency.append(BridgeQueuedFrame(priority: priority, data: data, enqueuedAt: now, completion: completion))
            stats.framesEnqueuedEmergency &+= 1
        }

        if totalQueuedBytes > stats.peakQueuedBytes {
            stats.peakQueuedBytes = totalQueuedBytes
        }
        return (.enqueued, evictedCompletions)
    }

    enum NextStep {
        case writeChunk(Data, UInt64)
        case stop
        case drop(MatchRoomMultilinkBLEPeerDropReason)
    }

    mutating func nextStep(at now: TimeInterval,
                           mtu: MatchRoomBluetoothMTU,
                           stallTimeout: TimeInterval) -> NextStep {
        if driverCallInFlight { return .stop }
        if isStalled(at: now, timeout: stallTimeout) { return .drop(.sendStalled) }
        if waitingWriteReady { return .stop }

        if inFlight == nil {
            guard let nextFrame = popHighestPriority() else { return .stop }
            switch fragmenter.fragment(nextFrame.data, mtu: mtu) {
            case .success(let fragments):
                inFlight = BridgeInFlightFrame(priority: nextFrame.priority,
                                               frameBytes: nextFrame.data.count,
                                               enqueuedAt: nextFrame.enqueuedAt,
                                               fragments: fragments,
                                               nextIndex: 0,
                                               completion: nextFrame.completion)
            case .failure(let error):
                // 重新归还 completion 以便外层按失败完成回调。
                if let cb = nextFrame.completion {
                    emergency.insert(BridgeQueuedFrame(priority: nextFrame.priority, data: Data(),
                                                       enqueuedAt: nextFrame.enqueuedAt, completion: cb), at: 0)
                }
                return .drop(.sarError(error))
            }
        }

        guard let active = inFlight else { return .stop }
        let chunk = active.fragments[active.nextIndex]
        if chunk.count > mtu.writePayloadLimit {
            return .drop(.mtuExceededInFlight(chunkLength: chunk.count, currentMTU: mtu.writePayloadLimit))
        }
        driverCallInFlight = true
        writeToken &+= 1
        return .writeChunk(chunk, writeToken)
    }

    enum FinishOutcome {
        case accepted(frameCompleted: ((MatchRoomMultilinkWriteOutcome) -> Void)?)
        case backpressured
        case unavailable
        case ignored
    }

    mutating func finishWrite(token: UInt64,
                              chunkLength: Int,
                              result: MatchRoomBluetoothWriteResult,
                              stats: inout MatchRoomMultilinkBLELinkStats) -> FinishOutcome {
        guard driverCallInFlight, writeToken == token else { return .ignored }
        driverCallInFlight = false
        switch result {
        case .accepted:
            stats.fragmentsTX &+= 1
            stats.bytesTX &+= UInt64(chunkLength)
            guard var active = inFlight else { return .accepted(frameCompleted: nil) }
            active.nextIndex += 1
            if active.nextIndex >= active.fragments.count {
                switch active.priority {
                case .emergency: stats.framesTransmittedEmergency &+= 1
                case .critical: stats.framesTransmittedCritical &+= 1
                case .bulk: stats.framesTransmittedBulk &+= 1
                }
                let cb = active.completion
                inFlight = nil
                return .accepted(frameCompleted: cb)
            } else {
                inFlight = active
                return .accepted(frameCompleted: nil)
            }
        case .backpressured:
            waitingWriteReady = (readyToken != token)
            stats.backpressureEvents &+= 1
            return .backpressured
        case .unavailable:
            return .unavailable
        }
    }

    mutating func drainAllCompletions() -> [(MatchRoomMultilinkWriteOutcome) -> Void] {
        var callbacks: [(MatchRoomMultilinkWriteOutcome) -> Void] = []
        if let cb = inFlight?.completion { callbacks.append(cb) }
        for item in emergency { if let cb = item.completion { callbacks.append(cb) } }
        for item in critical { if let cb = item.completion { callbacks.append(cb) } }
        for item in bulk { if let cb = item.completion { callbacks.append(cb) } }
        emergency.removeAll()
        critical.removeAll()
        bulk.removeAll()
        queuedBytes = 0
        inFlight = nil
        waitingWriteReady = false
        driverCallInFlight = false
        return callbacks
    }

    private mutating func popHighestPriority() -> BridgeQueuedFrame? {
        let popped: BridgeQueuedFrame?
        if !emergency.isEmpty {
            popped = emergency.removeFirst()
        } else if !critical.isEmpty {
            popped = critical.removeFirst()
        } else if !bulk.isEmpty {
            popped = bulk.removeFirst()
        } else {
            popped = nil
        }
        if let frame = popped {
            queuedBytes = max(0, queuedBytes - frame.data.count)
        }
        return popped
    }
}

private struct BridgeBoundedIncidentDedup {
    let capacity: Int
    private var order: [MatchRoomMultilinkProtocol.Incident] = []
    private var set: Set<MatchRoomMultilinkProtocol.Incident> = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    mutating func record(_ incident: MatchRoomMultilinkProtocol.Incident) -> Bool {
        if set.contains(incident) { return false }
        if order.count >= capacity, !order.isEmpty {
            let evicted = order.removeFirst()
            set.remove(evicted)
        }
        order.append(incident)
        set.insert(incident)
        return true
    }
}

private enum BridgeOrdinaryDedupOutcome {
    case fresh
    case duplicate
    case conflict
}

private struct BridgeBoundedOrdinaryDedup {
    private struct Signature: Hashable {
        let crc: UInt32
        let length: Int
    }

    let capacity: Int
    private var order: [MatchRoomMultilinkProtocol.MessageKey] = []
    private var map: [MatchRoomMultilinkProtocol.MessageKey: Signature] = [:]

    init(capacity: Int) {
        self.capacity = capacity
    }

    mutating func record(key: MatchRoomMultilinkProtocol.MessageKey, rawFrame: Data) -> BridgeOrdinaryDedupOutcome {
        let sig = Signature(crc: CRC32C.checksum(rawFrame), length: rawFrame.count)
        if let existing = map[key] {
            return existing == sig ? .duplicate : .conflict
        }
        if order.count >= capacity, !order.isEmpty {
            let evicted = order.removeFirst()
            map.removeValue(forKey: evicted)
        }
        order.append(key)
        map[key] = sig
        return .fresh
    }
}

// MARK: - 注入到 P3 适配器的 BLE 桥接连接端点

/// 由 `MatchRoomMultilinkBLEBridge` 派发的单对端 `MatchRoomMultilinkLinkConnection`。
/// 支持先 `attach` 再 `open()` 与先 `open()` 再 `attach`，按代次隔离旧实例关闭操作。
public final class MatchRoomMultilinkBLEBridgeConnection: MatchRoomMultilinkLinkConnection, @unchecked Sendable {
    public let peerID: MatchRoomBluetoothPeerID
    public let connectionID = UUID()

    private let callbackLock = NSLock()
    private var onFrameStorage: ((Data) -> Void)?
    private var onCloseStorage: ((String) -> Void)?
    private var closedFlag = false
    private var attachedGeneration: UInt64?

    private weak var bridge: MatchRoomMultilinkBLEBridge?

    public var onFrame: ((Data) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return onFrameStorage
        }
        set {
            callbackLock.lock()
            onFrameStorage = newValue
            callbackLock.unlock()
        }
    }

    public var onClose: ((String) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return onCloseStorage
        }
        set {
            callbackLock.lock()
            onCloseStorage = newValue
            callbackLock.unlock()
        }
    }

    public var generation: UInt64? {
        callbackLock.lock()
        defer { callbackLock.unlock() }
        return attachedGeneration
    }

    public var isConnected: Bool {
        guard let bridge else { return false }
        return bridge.isConnectionActive(self)
    }

    fileprivate init(bridge: MatchRoomMultilinkBLEBridge, peerID: MatchRoomBluetoothPeerID, generation: UInt64?) {
        self.bridge = bridge
        self.peerID = peerID
        self.attachedGeneration = generation
    }

    fileprivate func bindGeneration(_ generation: UInt64) {
        callbackLock.lock()
        attachedGeneration = generation
        callbackLock.unlock()
    }

    fileprivate func deliverInboundFrame(_ data: Data) {
        callbackLock.lock()
        let handler = closedFlag ? nil : onFrameStorage
        callbackLock.unlock()
        handler?(data)
    }

    fileprivate func markClosedAndTakeOnClose() -> ((String) -> Void)? {
        callbackLock.lock()
        guard !closedFlag else {
            callbackLock.unlock()
            return nil
        }
        closedFlag = true
        let handler = onCloseStorage
        onCloseStorage = nil
        onFrameStorage = nil
        callbackLock.unlock()
        return handler
    }

    /// 主动发起底层 BLE 建链；底层完成后通过 `bridge.onPeerConnected(peerID, ...)` 激活链路。
    @discardableResult
    public func open() -> Bool {
        guard let bridge else { return false }
        return bridge.openLinkForConnection(self)
    }

    public func write(_ data: Data, completion: @escaping (MatchRoomMultilinkWriteOutcome) -> Void) {
        guard let bridge else {
            completion(.failed("linkUnavailable"))
            return
        }
        bridge.writeFromConnection(self, data: data, completion: completion)
    }

    public func close() {
        bridge?.closeConnection(self, reason: .stopped)
    }
}

// MARK: - 多对端 MSRM v2 BLE P3 桥接协调器

/// 显式门控的 Swift 侧 MSRM v2 BLE P3 链路桥，连接 `MatchRoomMultilinkBLETransport` / P3 适配器
/// 与 `DSCoreBluetoothProtoFFI` / `crates/mds-ble` 契约。
public final class MatchRoomMultilinkBLEBridge: @unchecked Sendable {
    public static let prototypeBoundary = MatchRoomMultilinkBLEPrototypeBoundary.experimental

    private final class PeerLinkState {
        let peerID: MatchRoomBluetoothPeerID
        let generation: UInt64
        var mtu: MatchRoomBluetoothMTU
        var outbox: BridgePeerOutbox
        var reassembler: MatchRoomBluetoothReassembler
        weak var connection: MatchRoomMultilinkBLEBridgeConnection?

        init(peerID: MatchRoomBluetoothPeerID,
             generation: UInt64,
             mtu: MatchRoomBluetoothMTU,
             limits: MatchRoomMultilinkBLEBridgeLimits,
             connection: MatchRoomMultilinkBLEBridgeConnection?) {
            self.peerID = peerID
            self.generation = generation
            self.mtu = mtu
            self.outbox = BridgePeerOutbox()
            self.reassembler = MatchRoomBluetoothReassembler(timeout: limits.reassemblyTimeout,
                                                             expectedVersion: MatchRoomMultilinkProtocol.version)
            self.connection = connection
        }
    }

    private struct PendingConnectionState {
        weak var connection: MatchRoomMultilinkBLEBridgeConnection?
        var beforeOpen: (data: Data, priority: MatchRoomMultilinkBLEFramePriority,
                         enqueuedAt: TimeInterval, completion: (MatchRoomMultilinkWriteOutcome) -> Void)?
    }

    public let driver: any MatchRoomMultilinkBLELinkDriver
    public let limits: MatchRoomMultilinkBLEBridgeLimits
    public let gate: MatchRoomMultilinkBluetoothGate

    private let clock: any MatchRoomClock
    private let lock = NSLock()
    private var eventCallback: ((MatchRoomMultilinkBLEBridgeEvent) -> Void)?
    private var currentAdapterState: MatchRoomBluetoothAdapterState
    private var advertisedUUIDStorage: MatchRoomBluetoothUUID?
    private var scanningUUIDStorage: MatchRoomBluetoothUUID?
    private var nextGeneration: UInt64 = 1
    private var peers: [MatchRoomBluetoothPeerID: PeerLinkState] = [:]
    private var pendingConnections: [MatchRoomBluetoothPeerID: PendingConnectionState] = [:]
    private var statsByPeer: [MatchRoomBluetoothPeerID: MatchRoomMultilinkBLELinkStats] = [:]
    private var seenIncidents: BridgeBoundedIncidentDedup
    private var seenOrdinary: BridgeBoundedOrdinaryDedup
    private var eventBuffer: [MatchRoomMultilinkBLEBridgeEvent] = []
    private var stopped = false

    public var onEvent: ((MatchRoomMultilinkBLEBridgeEvent) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return eventCallback
        }
        set {
            lock.lock()
            eventCallback = newValue
            lock.unlock()
        }
    }

    public var adapterState: MatchRoomBluetoothAdapterState {
        lock.lock()
        defer { lock.unlock() }
        return currentAdapterState
    }

    public var advertisedUUID: MatchRoomBluetoothUUID? {
        lock.lock()
        defer { lock.unlock() }
        return advertisedUUIDStorage
    }

    public var scanningUUID: MatchRoomBluetoothUUID? {
        lock.lock()
        defer { lock.unlock() }
        return scanningUUIDStorage
    }

    public var activePeerIDs: [MatchRoomBluetoothPeerID] {
        lock.lock()
        defer { lock.unlock() }
        return peers.keys.sorted()
    }

    public var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// 默认门控严格为 `.productionDisabled`（fail-closed）；必须显式传入 `.experimentalBridgeOptIn`。
    public init(driver: any MatchRoomMultilinkBLELinkDriver,
                limits: MatchRoomMultilinkBLEBridgeLimits = MatchRoomMultilinkBLEBridgeLimits(),
                gate: MatchRoomMultilinkBluetoothGate = .productionDisabled,
                clock: any MatchRoomClock = MatchRoomSystemClock()) throws {
        guard gate.permitsExperimentalBridge else {
            throw MatchRoomMultilinkBLEBridgeError.productionGateClosed
        }
        guard limits.isValid else {
            throw MatchRoomMultilinkBLEBridgeError.invalidLimits
        }
        guard driver.adapterState == .poweredOn else {
            throw MatchRoomMultilinkBLEBridgeError.adapterUnavailable
        }
        self.driver = driver
        self.limits = limits
        self.gate = gate
        self.clock = clock
        self.currentAdapterState = driver.adapterState
        self.seenIncidents = BridgeBoundedIncidentDedup(capacity: limits.maxSeenIncidents)
        self.seenOrdinary = BridgeBoundedOrdinaryDedup(capacity: limits.maxSeenOrdinaryKeys)
    }

    // MARK: 只读观测

    public func isPeerConnected(_ peerID: MatchRoomBluetoothPeerID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return peers[peerID] != nil
    }

    public func peerGeneration(_ peerID: MatchRoomBluetoothPeerID) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return peers[peerID]?.generation
    }

    public func peerQueuedBytes(_ peerID: MatchRoomBluetoothPeerID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return peers[peerID]?.outbox.totalQueuedBytes ?? 0
    }

    public func peerQueuedFrames(_ peerID: MatchRoomBluetoothPeerID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return peers[peerID]?.outbox.totalQueuedFrames ?? 0
    }

    public func peerReassemblyBufferedBytes(_ peerID: MatchRoomBluetoothPeerID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return peers[peerID]?.reassembler.bytesBuffered ?? 0
    }

    public func peerIsMidReassembly(_ peerID: MatchRoomBluetoothPeerID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return peers[peerID]?.reassembler.isMidFrame ?? false
    }

    public func peerStats(_ peerID: MatchRoomBluetoothPeerID) -> MatchRoomMultilinkBLELinkStats? {
        lock.lock()
        defer { lock.unlock() }
        return statsByPeer[peerID]
    }

    public func drainEvents() -> [MatchRoomMultilinkBLEBridgeEvent] {
        lock.lock()
        let copy = eventBuffer
        eventBuffer.removeAll(keepingCapacity: true)
        lock.unlock()
        return copy
    }

    // MARK: 发现控制（RoomMeta v2 与 Service UUID v2）

    @discardableResult
    public func startAdvertising(roomCode: MatchRoomCode,
                                 displayName: String,
                                 capabilities: MatchRoomMultilinkProtocol.Capabilities = .all) -> Bool {
        lock.lock()
        let permitted = !stopped && currentAdapterState == .poweredOn
        lock.unlock()
        guard permitted else { return false }

        let meta = MatchRoomMultilinkBluetoothMeta(topology: driver.topology,
                                                   displayName: displayName,
                                                   capabilities: capabilities)
        guard let metaPayload = try? meta.encode() else { return false }
        let serviceUUID = MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: roomCode, topology: driver.topology)
        guard driver.startAdvertising(serviceUUID: serviceUUID, metaPayload: metaPayload) else {
            return false
        }
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []
        lock.lock()
        if !stopped && currentAdapterState == .poweredOn {
            advertisedUUIDStorage = serviceUUID
            eventsToEmit.append(.advertisingStarted(serviceUUID))
            eventBuffer.append(contentsOf: eventsToEmit)
        } else {
            lock.unlock()
            driver.stopAdvertising()
            return false
        }
        let callback = eventCallback
        lock.unlock()
        for event in eventsToEmit { callback?(event) }
        return true
    }

    public func stopAdvertising() {
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []
        lock.lock()
        let hadAdvert = advertisedUUIDStorage != nil
        advertisedUUIDStorage = nil
        if hadAdvert {
            eventsToEmit.append(.advertisingStopped)
            eventBuffer.append(contentsOf: eventsToEmit)
        }
        let callback = eventCallback
        lock.unlock()
        if hadAdvert {
            driver.stopAdvertising()
            for event in eventsToEmit { callback?(event) }
        }
    }

    public func onAdvertisingFailed(_ reason: MatchRoomBluetoothAdvertisingFailReason) {
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []
        lock.lock()
        guard advertisedUUIDStorage != nil else {
            lock.unlock()
            return
        }
        advertisedUUIDStorage = nil
        eventsToEmit = [.advertisingFailed(reason), .advertisingStopped]
        eventBuffer.append(contentsOf: eventsToEmit)
        let callback = eventCallback
        lock.unlock()
        driver.stopAdvertising()
        for event in eventsToEmit { callback?(event) }
    }

    @discardableResult
    public func startScanning(roomCode: MatchRoomCode) -> Bool {
        lock.lock()
        let permitted = !stopped && currentAdapterState == .poweredOn
        lock.unlock()
        guard permitted else { return false }

        let serviceUUID = MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: roomCode, topology: driver.topology)
        guard driver.startScanning(serviceUUID: serviceUUID) else {
            return false
        }
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []
        lock.lock()
        if !stopped && currentAdapterState == .poweredOn {
            scanningUUIDStorage = serviceUUID
            eventsToEmit.append(.scanningStarted(serviceUUID))
            eventBuffer.append(contentsOf: eventsToEmit)
        } else {
            lock.unlock()
            driver.stopScanning()
            return false
        }
        let callback = eventCallback
        lock.unlock()
        for event in eventsToEmit { callback?(event) }
        return true
    }

    public func stopScanning() {
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []
        lock.lock()
        let hadScan = scanningUUIDStorage != nil
        scanningUUIDStorage = nil
        if hadScan {
            eventsToEmit.append(.scanningStopped)
            eventBuffer.append(contentsOf: eventsToEmit)
        }
        let callback = eventCallback
        lock.unlock()
        if hadScan {
            driver.stopScanning()
            for event in eventsToEmit { callback?(event) }
        }
    }

    public func onScanStopped(_ reason: MatchRoomBluetoothScanStopReason) {
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []
        lock.lock()
        guard scanningUUIDStorage != nil else {
            lock.unlock()
            return
        }
        scanningUUIDStorage = nil
        eventsToEmit = [.platformScanningStopped(reason), .scanningStopped]
        eventBuffer.append(contentsOf: eventsToEmit)
        let callback = eventCallback
        lock.unlock()
        driver.stopScanning()
        for event in eventsToEmit { callback?(event) }
    }

    /// 严格校验收到的 RoomMeta v2 广播元数据（v1 或畸形元数据直接丢弃）。
    @discardableResult
    public func onPeerDiscovered(_ peerID: MatchRoomBluetoothPeerID, metaPayload: Data) -> Bool {
        guard case .success(let meta) = MatchRoomMultilinkBluetoothMeta.decode(metaPayload) else {
            return false
        }
        lock.lock()
        guard !stopped, currentAdapterState == .poweredOn else {
            lock.unlock()
            return false
        }
        let event = MatchRoomMultilinkBLEBridgeEvent.peerDiscovered(peerID: peerID, meta: meta)
        eventBuffer.append(event)
        let callback = eventCallback
        lock.unlock()
        callback?(event)
        return true
    }

    // MARK: P3 连接端点派发

    /// 为指定 BLE 对端创建注入到 P3 多路适配器的连接端点。
    /// 若底层该对端已连上则立即绑定当前代次；否则进入待建链槽位，等待 `open()` 与 `onPeerConnected`。
    public func makeConnection(for peerID: MatchRoomBluetoothPeerID) throws -> MatchRoomMultilinkBLEBridgeConnection {
        var replacedClose: ((String) -> Void)?
        var replacedBeforeOpen: ((MatchRoomMultilinkWriteOutcome) -> Void)?

        lock.lock()
        guard !stopped else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.stopped
        }
        guard currentAdapterState == .poweredOn else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.adapterUnavailable
        }

        let connection: MatchRoomMultilinkBLEBridgeConnection
        if let active = peers[peerID] {
            if let old = active.connection {
                replacedClose = old.markClosedAndTakeOnClose()
            }
            connection = MatchRoomMultilinkBLEBridgeConnection(bridge: self, peerID: peerID, generation: active.generation)
            active.connection = connection
        } else {
            if let oldPending = pendingConnections.removeValue(forKey: peerID) {
                replacedClose = oldPending.connection?.markClosedAndTakeOnClose()
                replacedBeforeOpen = oldPending.beforeOpen?.completion
            }
            connection = MatchRoomMultilinkBLEBridgeConnection(bridge: self, peerID: peerID, generation: nil)
            pendingConnections[peerID] = PendingConnectionState(connection: connection, beforeOpen: nil)
        }
        lock.unlock()

        replacedClose?("replaced")
        replacedBeforeOpen?(.failed("replaced"))
        return connection
    }

    // MARK: 对端生命周期与适配器状态回调

    /// 注册或重连一个对端，始终分配新代次并清空旧半帧与出站队列。
    @discardableResult
    public func onPeerConnected(_ peerID: MatchRoomBluetoothPeerID,
                                mtuPayload: Int? = nil,
                                at now: TimeInterval? = nil) throws -> UInt64 {
        let resolvedPayload = mtuPayload ?? driver.negotiatedPayloadLimit(for: peerID)
        let mtu = MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(resolvedPayload)
        let ts = resolve(now)

        var previousDropActions: DropCleanup?
        var evictedCallbacks: [(MatchRoomMultilinkWriteOutcome) -> Void] = []
        var overflowDropActions: DropCleanup?
        var beforeOpenFailedCallback: (((MatchRoomMultilinkWriteOutcome) -> Void), String)?
        var shouldFlush = false
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []

        lock.lock()
        guard !stopped else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.stopped
        }
        guard currentAdapterState == .poweredOn else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.adapterUnavailable
        }
        if peers[peerID] != nil {
            previousDropActions = removePeerLocked(peerID, reason: .peerDisconnected, closeDriver: false)
        }
        guard peers.count < limits.maxPeers else {
            lock.unlock()
            if let previousDropActions { executeDropCleanup(previousDropActions) }
            throw MatchRoomMultilinkBLEBridgeError.maxPeersReached
        }

        let generation = nextGeneration
        nextGeneration = nextGeneration == .max ? .max : nextGeneration + 1

        var stats = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
        if stats.generation > 0 {
            stats.reconnects &+= 1
        }
        stats.generation = generation
        stats.currentMTU = mtu.writePayloadLimit
        statsByPeer[peerID] = stats

        let pending = pendingConnections.removeValue(forKey: peerID)
        let attachedConnection = pending?.connection
        attachedConnection?.bindGeneration(generation)

        let peerState = PeerLinkState(peerID: peerID,
                                      generation: generation,
                                      mtu: mtu,
                                      limits: limits,
                                      connection: attachedConnection)
        peers[peerID] = peerState

        let connectedEvent = MatchRoomMultilinkBLEBridgeEvent.peerConnected(
            peerID: peerID, generation: generation, mtu: mtu.writePayloadLimit
        )
        eventBuffer.append(connectedEvent)
        eventsToEmit.append(connectedEvent)

        if let buffered = pending?.beforeOpen {
            var mutableStats = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
            let result = peerState.outbox.enqueue(priority: buffered.priority,
                                                  data: buffered.data,
                                                  at: buffered.enqueuedAt,
                                                  limits: limits,
                                                  stats: &mutableStats,
                                                  completion: buffered.completion)
            statsByPeer[peerID] = mutableStats
            evictedCallbacks = result.evictedCompletions
            switch result.outcome {
            case .enqueued:
                shouldFlush = true
            case .bulkDroppedBackpressure:
                beforeOpenFailedCallback = (buffered.completion, "bulkDroppedBackpressure")
            case .emergencyQueueFull:
                beforeOpenFailedCallback = (buffered.completion, "emergencyQueueFull")
            case .criticalOverflow:
                beforeOpenFailedCallback = (buffered.completion, "criticalQueueOverflow")
                overflowDropActions = removePeerLocked(peerID, reason: .criticalQueueOverflow, closeDriver: true)
            }
        }
        let callback = eventCallback
        lock.unlock()

        if let previousDropActions { executeDropCleanup(previousDropActions) }
        for event in eventsToEmit { callback?(event) }
        for evicted in evictedCallbacks { evicted(.failed("evictedForPriority")) }
        if let (cb, reason) = beforeOpenFailedCallback { cb(.failed(reason)) }
        if let overflowDropActions { executeDropCleanup(overflowDropActions) }

        if shouldFlush {
            _ = flushPeer(peerID, at: ts, maxChunks: Int.max)
        }
        return generation
    }

    /// 对端物理断开：清理该对端出站队列与半帧缓冲，不伪造急停事件，不影响其他健康对端或非 BLE 路径。
    public func onPeerDisconnected(_ peerID: MatchRoomBluetoothPeerID, generation: UInt64? = nil) {
        var cleanup: DropCleanup?
        var pendingClose: ((String) -> Void)?
        var pendingWrite: ((MatchRoomMultilinkWriteOutcome) -> Void)?

        lock.lock()
        if let existing = peers[peerID] {
            if let generation, existing.generation != generation {
                lock.unlock()
                return
            }
            cleanup = removePeerLocked(peerID, reason: .peerDisconnected, closeDriver: false)
        } else if generation == nil, let pending = pendingConnections.removeValue(forKey: peerID) {
            pendingClose = pending.connection?.markClosedAndTakeOnClose()
            pendingWrite = pending.beforeOpen?.completion
        }
        lock.unlock()

        if let cleanup { executeDropCleanup(cleanup) }
        pendingClose?("peerDisconnected")
        pendingWrite?(.failed("peerDisconnected"))
    }

    /// 适配器状态变更（fail-closed）：离开 `.poweredOn` 时立即清理所有活跃 BLE 路径与广播/扫描，
    /// 绝不伪造急停事件，也不阻塞健康以太网 / Wi-Fi 路径；恢复 `.poweredOn` 后允许重新建链。
    public func onAdapterStateChanged(_ newState: MatchRoomBluetoothAdapterState) {
        var cleanups: [DropCleanup] = []
        var pendingClosures: [(((String) -> Void)?, ((MatchRoomMultilinkWriteOutcome) -> Void)?)] = []
        var stopAdv = false
        var stopScan = false
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []

        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        currentAdapterState = newState
        let stateEvent = MatchRoomMultilinkBLEBridgeEvent.adapterStateChanged(newState)
        eventBuffer.append(stateEvent)
        eventsToEmit.append(stateEvent)

        if newState != .poweredOn {
            if advertisedUUIDStorage != nil {
                advertisedUUIDStorage = nil
                stopAdv = true
                let ev = MatchRoomMultilinkBLEBridgeEvent.advertisingStopped
                eventBuffer.append(ev)
                eventsToEmit.append(ev)
            }
            if scanningUUIDStorage != nil {
                scanningUUIDStorage = nil
                stopScan = true
                let ev = MatchRoomMultilinkBLEBridgeEvent.scanningStopped
                eventBuffer.append(ev)
                eventsToEmit.append(ev)
            }
            for peerID in peers.keys.sorted() {
                if let cleanup = removePeerLocked(peerID, reason: .adapterUnavailable(newState), closeDriver: true) {
                    cleanups.append(cleanup)
                }
            }
            for peerID in pendingConnections.keys.sorted() {
                if let pending = pendingConnections.removeValue(forKey: peerID) {
                    pendingClosures.append((pending.connection?.markClosedAndTakeOnClose(), pending.beforeOpen?.completion))
                }
            }
        }
        let callback = eventCallback
        lock.unlock()

        for event in eventsToEmit { callback?(event) }
        if stopAdv { driver.stopAdvertising() }
        if stopScan { driver.stopScanning() }
        let reasonText = MatchRoomMultilinkBLEPeerDropReason.adapterUnavailable(newState).description
        for cleanup in cleanups { executeDropCleanup(cleanup) }
        for (onClose, onWrite) in pendingClosures {
            onClose?(reasonText)
            onWrite?(.failed(reasonText))
        }
    }

    /// 通知对端协商 MTU 变化（会话中动态适配；若正在发送的分片超出缩减后的 MTU，将在下次发送时 fail-closed）。
    public func updatePeerMTU(_ peerID: MatchRoomBluetoothPeerID, payloadLimit: Int) {
        let clamped = MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(payloadLimit)
        var eventToEmit: MatchRoomMultilinkBLEBridgeEvent?

        lock.lock()
        if let peer = peers[peerID], peer.mtu != clamped {
            let old = peer.mtu.writePayloadLimit
            peer.mtu = clamped
            var stats = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
            stats.currentMTU = clamped.writePayloadLimit
            if clamped.writePayloadLimit < old {
                stats.mtuShrinkEvents &+= 1
            }
            statsByPeer[peerID] = stats
            let ev = MatchRoomMultilinkBLEBridgeEvent.mtuUpdated(
                peerID: peerID, oldMTU: old, newMTU: clamped.writePayloadLimit
            )
            eventBuffer.append(ev)
            eventToEmit = ev
        }
        let callback = eventCallback
        lock.unlock()

        if let eventToEmit { callback?(eventToEmit) }
    }

    // MARK: 入队、广播与轮询发送

    @discardableResult
    public func enqueueFrame(_ frame: MatchRoomMultilinkProtocol.Frame,
                             to peerID: MatchRoomBluetoothPeerID,
                             at now: TimeInterval? = nil) throws -> MatchRoomMultilinkBLEEnqueueOutcome {
        let encoded: Data
        do {
            encoded = try MatchRoomMultilinkCodec.encode(frame)
        } catch let error as MatchRoomEncodeError {
            throw MatchRoomMultilinkBLEBridgeError.encodeFailed(error)
        } catch {
            throw MatchRoomMultilinkBLEBridgeError.encodeFailed(.malformed)
        }
        return try enqueueValidated(data: encoded,
                                    priority: MatchRoomMultilinkBLEFramePriority.of(frame),
                                    to: peerID,
                                    at: resolve(now),
                                    completion: nil)
    }

    /// 严格解码校验原始线缆字节为合法 MSRM v2 帧后入队（拒绝 v1、坏 CRC、截断与畸形帧）。
    @discardableResult
    public func enqueueRawFrame(_ rawWire: Data,
                                to peerID: MatchRoomBluetoothPeerID,
                                at now: TimeInterval? = nil) throws -> MatchRoomMultilinkBLEEnqueueOutcome {
        switch MatchRoomMultilinkCodec.decode(rawWire) {
        case .failure(let error):
            throw MatchRoomMultilinkBLEBridgeError.decodeFailed(error)
        case .success(let frame):
            return try enqueueValidated(data: rawWire,
                                        priority: MatchRoomMultilinkBLEFramePriority.of(frame),
                                        to: peerID,
                                        at: resolve(now),
                                        completion: nil)
        }
    }

    /// 向全部活跃对端独立入队同一已验证 MSRM v2 帧；单个对端溢出仅隔离该对端，绝不阻塞其余对端。
    @discardableResult
    public func broadcast(_ frame: MatchRoomMultilinkProtocol.Frame,
                          at now: TimeInterval? = nil) throws -> [MatchRoomBluetoothPeerID: MatchRoomMultilinkBLEEnqueueOutcome] {
        let encoded: Data
        do {
            encoded = try MatchRoomMultilinkCodec.encode(frame)
        } catch let error as MatchRoomEncodeError {
            throw MatchRoomMultilinkBLEBridgeError.encodeFailed(error)
        } catch {
            throw MatchRoomMultilinkBLEBridgeError.encodeFailed(.malformed)
        }
        let priority = MatchRoomMultilinkBLEFramePriority.of(frame)
        let ts = resolve(now)

        lock.lock()
        guard !stopped else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.stopped
        }
        guard currentAdapterState == .poweredOn else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.adapterUnavailable
        }
        let targets = peers.keys.sorted()
        lock.unlock()

        var results: [MatchRoomBluetoothPeerID: MatchRoomMultilinkBLEEnqueueOutcome] = [:]
        for peerID in targets {
            if let outcome = try? enqueueValidated(data: encoded, priority: priority, to: peerID, at: ts, completion: nil) {
                results[peerID] = outcome
            }
        }
        return results
    }

    /// 收到对端写就绪回调（支持按代次防旧回调污染）；解除背压并继续续传。
    @discardableResult
    public func onReadyToWrite(for peerID: MatchRoomBluetoothPeerID,
                               generation: UInt64? = nil,
                               autoFlush: Bool = true,
                               at now: TimeInterval? = nil) -> Bool {
        lock.lock()
        guard !stopped, currentAdapterState == .poweredOn, let peer = peers[peerID] else {
            lock.unlock()
            return false
        }
        if let generation, peer.generation != generation {
            lock.unlock()
            return false
        }
        peer.outbox.markWriteReady()
        lock.unlock()

        if autoFlush {
            _ = flushPeer(peerID, at: resolve(now), maxChunks: Int.max)
        }
        return true
    }

    /// 按轮次向每个活跃对端最多冲刷 `maxChunksPerPeer` 个 BT-SAR 分片。
    /// 被背压或卡滞的慢对端绝不阻塞同一轮中的健康对端。
    @discardableResult
    public func flushRound(at now: TimeInterval? = nil, maxChunksPerPeer: Int = 64) -> Int {
        guard maxChunksPerPeer > 0 else { return 0 }
        let ts = resolve(now)

        lock.lock()
        let alreadyStopped = stopped
        lock.unlock()
        guard !alreadyStopped else { return 0 }

        let liveAdapter = driver.adapterState
        if liveAdapter != .poweredOn {
            onAdapterStateChanged(liveAdapter)
            return 0
        }

        lock.lock()
        guard !stopped, currentAdapterState == .poweredOn else {
            lock.unlock()
            return 0
        }
        let peerIDs = peers.keys.sorted()
        lock.unlock()

        var totalSent = 0
        for peerID in peerIDs {
            totalSent += flushPeer(peerID, at: ts, maxChunks: maxChunksPerPeer)
        }
        return totalSent
    }

    /// 周期维护：检查每个对端的半帧重组超时、慢对端发送滞留超时与待建链握手超时，并对可写对端续传。
    public func step(at now: TimeInterval? = nil) {
        let ts = resolve(now)

        lock.lock()
        let alreadyStopped = stopped
        lock.unlock()
        guard !alreadyStopped else { return }

        let liveAdapter = driver.adapterState
        if liveAdapter != .poweredOn {
            onAdapterStateChanged(liveAdapter)
            return
        }

        var cleanups: [DropCleanup] = []
        var timedOutPending: [(((String) -> Void)?, ((MatchRoomMultilinkWriteOutcome) -> Void)?)] = []
        var flushCandidates: [MatchRoomBluetoothPeerID] = []

        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        for peerID in pendingConnections.keys.sorted() {
            if let pending = pendingConnections[peerID],
               let buffered = pending.beforeOpen,
               ts.isFinite, ts >= buffered.enqueuedAt + limits.handshakeTimeout {
                pendingConnections.removeValue(forKey: peerID)
                timedOutPending.append((pending.connection?.markClosedAndTakeOnClose(), buffered.completion))
            }
        }
        for peerID in peers.keys.sorted() {
            guard let peer = peers[peerID] else { continue }
            if let sarError = peer.reassembler.checkTimeout(at: ts) {
                if let cleanup = removePeerLocked(peerID, reason: .sarError(sarError), closeDriver: true) {
                    cleanups.append(cleanup)
                }
            } else if peer.outbox.isStalled(at: ts, timeout: limits.sendStallTimeout) {
                if let cleanup = removePeerLocked(peerID, reason: .sendStalled, closeDriver: true) {
                    cleanups.append(cleanup)
                }
            } else if currentAdapterState == .poweredOn,
                      !peer.outbox.waitingWriteReady,
                      !peer.outbox.driverCallInFlight,
                      peer.outbox.totalQueuedFrames > 0 {
                flushCandidates.append(peerID)
            }
        }
        lock.unlock()

        for (onClose, onWrite) in timedOutPending {
            onClose?("handshakeTimedOut")
            onWrite?(.failed("handshakeTimedOut"))
        }
        for cleanup in cleanups { executeDropCleanup(cleanup) }
        for peerID in flushCandidates {
            _ = flushPeer(peerID, at: ts, maxChunks: Int.max)
        }
    }

    // MARK: 入站 BT-SAR 分片重组与 MSRM v2 解码

    /// 喂入来自 `peerID` 的单个 BT-SAR 分片（支持按 `generation` 丢弃旧代次残留分片）。
    /// 任何 BT-SAR 异常、MSRM v2 解码错误或同键异载荷冲突均立即 fail-closed 仅摘除该对端。
    @discardableResult
    public func onFragment(_ fragment: Data,
                           from peerID: MatchRoomBluetoothPeerID,
                           generation: UInt64? = nil,
                           at now: TimeInterval? = nil) -> MatchRoomMultilinkProtocol.Frame? {
        let ts = resolve(now)

        var dropCleanup: DropCleanup?
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []
        var deliveredFrame: (MatchRoomMultilinkProtocol.Frame, Data, MatchRoomMultilinkBLEBridgeConnection?)?

        lock.lock()
        guard !stopped, currentAdapterState == .poweredOn, let peer = peers[peerID] else {
            lock.unlock()
            return nil
        }
        if let generation, peer.generation != generation {
            lock.unlock()
            return nil
        }

        var stats = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
        stats.fragmentsRX &+= 1
        stats.bytesRX &+= UInt64(fragment.count)
        statsByPeer[peerID] = stats

        let sarResult = peer.reassembler.receive(fragment, at: ts)
        switch sarResult {
        case .success(.incomplete):
            lock.unlock()
            return nil
        case .failure(let sarError):
            dropCleanup = removePeerLocked(peerID, reason: .sarError(sarError), closeDriver: true)
            lock.unlock()
            if let dropCleanup { executeDropCleanup(dropCleanup) }
            return nil
        case .success(.frame(let rawFrame)):
            switch MatchRoomMultilinkCodec.decode(rawFrame) {
            case .failure(let decodeError):
                dropCleanup = removePeerLocked(peerID, reason: .decodeError(decodeError), closeDriver: true)
                lock.unlock()
                if let dropCleanup { executeDropCleanup(dropCleanup) }
                return nil
            case .success(.emergency(let incident)):
                let fresh = seenIncidents.record(incident)
                var updated = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
                updated.framesReceivedEmergency &+= 1
                statsByPeer[peerID] = updated
                let ev = MatchRoomMultilinkBLEBridgeEvent.emergencyReceived(
                    peerID: peerID, incident: incident, duplicate: !fresh
                )
                eventBuffer.append(ev)
                eventsToEmit.append(ev)
                deliveredFrame = (.emergency(incident), rawFrame, peer.connection)
            case .success(.ordinary(let message)):
                switch seenOrdinary.record(key: message.key, rawFrame: rawFrame) {
                case .conflict:
                    let conflictEvent = MatchRoomMultilinkBLEBridgeEvent.protocolConflict(
                        peerID: peerID, key: message.key
                    )
                    eventBuffer.append(conflictEvent)
                    eventsToEmit.append(conflictEvent)
                    dropCleanup = removePeerLocked(peerID, reason: .protocolConflict, closeDriver: true)
                    let callback = eventCallback
                    lock.unlock()
                    for event in eventsToEmit { callback?(event) }
                    if let dropCleanup { executeDropCleanup(dropCleanup) }
                    return nil
                case .fresh:
                    var updated = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
                    updated.framesReceivedOrdinary &+= 1
                    statsByPeer[peerID] = updated
                    let ev = MatchRoomMultilinkBLEBridgeEvent.ordinaryFrameReceived(
                        peerID: peerID, message: message, duplicate: false
                    )
                    eventBuffer.append(ev)
                    eventsToEmit.append(ev)
                    deliveredFrame = (.ordinary(message), rawFrame, peer.connection)
                case .duplicate:
                    var updated = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
                    updated.framesReceivedOrdinary &+= 1
                    statsByPeer[peerID] = updated
                    let ev = MatchRoomMultilinkBLEBridgeEvent.ordinaryFrameReceived(
                        peerID: peerID, message: message, duplicate: true
                    )
                    eventBuffer.append(ev)
                    eventsToEmit.append(ev)
                    deliveredFrame = (.ordinary(message), rawFrame, peer.connection)
                }
            }
        }
        let callback = eventCallback
        lock.unlock()

        for event in eventsToEmit { callback?(event) }
        if let (frame, rawFrame, connection) = deliveredFrame {
            connection?.deliverInboundFrame(rawFrame)
            return frame
        }
        return nil
    }

    /// 停止整个桥接器，清理所有活跃对端、待建链端点及广播/扫描状态（终态门闩）。
    public func stop() {
        var cleanups: [DropCleanup] = []
        var pendingClosures: [(((String) -> Void)?, ((MatchRoomMultilinkWriteOutcome) -> Void)?)] = []
        var stopAdv = false
        var stopScan = false
        var eventsToEmit: [MatchRoomMultilinkBLEBridgeEvent] = []

        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        stopped = true
        if advertisedUUIDStorage != nil {
            advertisedUUIDStorage = nil
            stopAdv = true
            let ev = MatchRoomMultilinkBLEBridgeEvent.advertisingStopped
            eventBuffer.append(ev)
            eventsToEmit.append(ev)
        }
        if scanningUUIDStorage != nil {
            scanningUUIDStorage = nil
            stopScan = true
            let ev = MatchRoomMultilinkBLEBridgeEvent.scanningStopped
            eventBuffer.append(ev)
            eventsToEmit.append(ev)
        }
        for peerID in peers.keys.sorted() {
            if let cleanup = removePeerLocked(peerID, reason: .stopped, closeDriver: true) {
                cleanups.append(cleanup)
            }
        }
        for peerID in pendingConnections.keys.sorted() {
            if let pending = pendingConnections.removeValue(forKey: peerID) {
                pendingClosures.append((pending.connection?.markClosedAndTakeOnClose(), pending.beforeOpen?.completion))
            }
        }
        let callback = eventCallback
        lock.unlock()

        for event in eventsToEmit { callback?(event) }
        if stopAdv { driver.stopAdvertising() }
        if stopScan { driver.stopScanning() }
        for cleanup in cleanups { executeDropCleanup(cleanup) }
        for (onClose, onWrite) in pendingClosures {
            onClose?("stopped")
            onWrite?(.failed("stopped"))
        }
    }

    // MARK: 内部连接桥接辅助

    fileprivate func isConnectionActive(_ connection: MatchRoomMultilinkBLEBridgeConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, let peer = peers[connection.peerID] else { return false }
        return peer.connection === connection && connection.generation == peer.generation
    }

    fileprivate func openLinkForConnection(_ connection: MatchRoomMultilinkBLEBridgeConnection) -> Bool {
        lock.lock()
        if stopped {
            lock.unlock()
            closeConnection(connection, reason: .stopped)
            return false
        }
        if currentAdapterState != .poweredOn {
            let state = currentAdapterState
            lock.unlock()
            closeConnection(connection, reason: .adapterUnavailable(state))
            return false
        }
        if let active = peers[connection.peerID], active.connection === connection {
            lock.unlock()
            return true
        }
        guard let pending = pendingConnections[connection.peerID], pending.connection === connection else {
            lock.unlock()
            return false
        }
        lock.unlock()

        let liveAdapter = driver.adapterState
        if liveAdapter != .poweredOn {
            onAdapterStateChanged(liveAdapter)
            closeConnection(connection, reason: .adapterUnavailable(liveAdapter))
            return false
        }

        let opened = driver.openLink(to: connection.peerID)
        if !opened {
            closeConnection(connection, reason: .writeUnavailable)
            return false
        }
        return true
    }

    fileprivate func writeFromConnection(_ connection: MatchRoomMultilinkBLEBridgeConnection,
                                         data: Data,
                                         completion: @escaping (MatchRoomMultilinkWriteOutcome) -> Void) {
        let priority: MatchRoomMultilinkBLEFramePriority
        switch MatchRoomMultilinkCodec.decode(data) {
        case .failure:
            closeConnection(connection, reason: .decodeError(.invalidField("outboundFrame")))
            completion(.failed("malformedFrame"))
            return
        case .success(let frame):
            priority = MatchRoomMultilinkBLEFramePriority.of(frame)
        }

        let ts = resolve(nil)
        var evictedCallbacks: [(MatchRoomMultilinkWriteOutcome) -> Void] = []
        var overflowCleanup: DropCleanup?
        var immediateFailure: String?
        var shouldFlush = false

        lock.lock()
        if stopped || currentAdapterState != .poweredOn {
            lock.unlock()
            completion(.failed("linkUnavailable"))
            return
        }
        if let peer = peers[connection.peerID], peer.connection === connection, connection.generation == peer.generation {
            var stats = statsByPeer[connection.peerID] ?? MatchRoomMultilinkBLELinkStats()
            let result = peer.outbox.enqueue(priority: priority,
                                             data: data,
                                             at: ts,
                                             limits: limits,
                                             stats: &stats,
                                             completion: completion)
            statsByPeer[connection.peerID] = stats
            evictedCallbacks = result.evictedCompletions
            switch result.outcome {
            case .enqueued:
                shouldFlush = true
            case .bulkDroppedBackpressure:
                immediateFailure = "bulkDroppedBackpressure"
            case .emergencyQueueFull:
                immediateFailure = "emergencyQueueFull"
            case .criticalOverflow:
                immediateFailure = "criticalQueueOverflow"
                overflowCleanup = removePeerLocked(connection.peerID, reason: .criticalQueueOverflow, closeDriver: true)
            }
            lock.unlock()
        } else if var pending = pendingConnections[connection.peerID],
                  pending.connection === connection,
                  pending.beforeOpen == nil {
            pending.beforeOpen = (data: data, priority: priority, enqueuedAt: ts, completion: completion)
            pendingConnections[connection.peerID] = pending
            lock.unlock()
        } else {
            lock.unlock()
            completion(.failed("linkUnavailable"))
            return
        }

        for evicted in evictedCallbacks { evicted(.failed("evictedForPriority")) }
        if let immediateFailure { completion(.failed(immediateFailure)) }
        if let overflowCleanup { executeDropCleanup(overflowCleanup) }
        if shouldFlush {
            _ = flushPeer(connection.peerID, at: ts, maxChunks: Int.max)
        }
    }

    fileprivate func closeConnection(_ connection: MatchRoomMultilinkBLEBridgeConnection,
                                     reason: MatchRoomMultilinkBLEPeerDropReason) {
        var cleanup: DropCleanup?
        var directClose: ((String) -> Void)?
        var pendingWrite: ((MatchRoomMultilinkWriteOutcome) -> Void)?

        lock.lock()
        if let peer = peers[connection.peerID], peer.connection === connection, connection.generation == peer.generation {
            cleanup = removePeerLocked(connection.peerID, reason: reason, closeDriver: true)
        } else if let pending = pendingConnections[connection.peerID], pending.connection === connection {
            pendingConnections.removeValue(forKey: connection.peerID)
            directClose = connection.markClosedAndTakeOnClose()
            pendingWrite = pending.beforeOpen?.completion
        } else {
            directClose = connection.markClosedAndTakeOnClose()
        }
        lock.unlock()

        if let cleanup { executeDropCleanup(cleanup) }
        directClose?(reason.description)
        pendingWrite?(.failed(reason.description))
    }

    // MARK: 内部调度与资源清理

    private struct DropCleanup {
        let peerID: MatchRoomBluetoothPeerID
        let reason: MatchRoomMultilinkBLEPeerDropReason
        let closeDriver: Bool
        let onClose: ((String) -> Void)?
        let writeCompletions: [(MatchRoomMultilinkWriteOutcome) -> Void]
        let event: MatchRoomMultilinkBLEBridgeEvent
        let eventCallback: ((MatchRoomMultilinkBLEBridgeEvent) -> Void)?
    }

    private func enqueueValidated(data: Data,
                                  priority: MatchRoomMultilinkBLEFramePriority,
                                  to peerID: MatchRoomBluetoothPeerID,
                                  at now: TimeInterval,
                                  completion: ((MatchRoomMultilinkWriteOutcome) -> Void)?) throws
        -> MatchRoomMultilinkBLEEnqueueOutcome {
        var evictedCallbacks: [(MatchRoomMultilinkWriteOutcome) -> Void] = []
        var overflowCleanup: DropCleanup?

        lock.lock()
        guard !stopped else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.stopped
        }
        guard currentAdapterState == .poweredOn else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.adapterUnavailable
        }
        guard let peer = peers[peerID] else {
            lock.unlock()
            throw MatchRoomMultilinkBLEBridgeError.peerNotConnected(peerID)
        }
        var stats = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
        let result = peer.outbox.enqueue(priority: priority,
                                         data: data,
                                         at: now,
                                         limits: limits,
                                         stats: &stats,
                                         completion: completion)
        statsByPeer[peerID] = stats
        evictedCallbacks = result.evictedCompletions
        if result.outcome == .criticalOverflow {
            overflowCleanup = removePeerLocked(peerID, reason: .criticalQueueOverflow, closeDriver: true)
        }
        lock.unlock()

        for evicted in evictedCallbacks { evicted(.failed("evictedForPriority")) }
        if let overflowCleanup { executeDropCleanup(overflowCleanup) }
        return result.outcome
    }

    private func flushPeer(_ peerID: MatchRoomBluetoothPeerID, at now: TimeInterval, maxChunks: Int) -> Int {
        var sentCount = 0
        while sentCount < maxChunks {
            let liveAdapter = driver.adapterState
            if liveAdapter != .poweredOn {
                onAdapterStateChanged(liveAdapter)
                return sentCount
            }
            let liveMTU = MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(
                driver.negotiatedPayloadLimit(for: peerID)
            )
            updatePeerMTU(peerID, payloadLimit: liveMTU.writePayloadLimit)

            var stepDrop: DropCleanup?
            var chunkToWrite: (Data, UInt64, UInt64)?

            lock.lock()
            guard !stopped, currentAdapterState == .poweredOn, let peer = peers[peerID] else {
                lock.unlock()
                return sentCount
            }
            let generation = peer.generation
            let next = peer.outbox.nextStep(at: now, mtu: peer.mtu, stallTimeout: limits.sendStallTimeout)
            switch next {
            case .stop:
                lock.unlock()
                return sentCount
            case .drop(let reason):
                stepDrop = removePeerLocked(peerID, reason: reason, closeDriver: true)
                lock.unlock()
                if let stepDrop { executeDropCleanup(stepDrop) }
                return sentCount
            case .writeChunk(let chunk, let token):
                chunkToWrite = (chunk, token, generation)
                lock.unlock()
            }

            guard let (chunk, token, activeGeneration) = chunkToWrite else { return sentCount }
            let writeResult = driver.writeFragment(chunk, to: peerID)

            var completedCallback: ((MatchRoomMultilinkWriteOutcome) -> Void)?
            var backpressureEvent: (MatchRoomMultilinkBLEBridgeEvent, ((MatchRoomMultilinkBLEBridgeEvent) -> Void)?)?
            var unavailableDrop: DropCleanup?
            var shouldContinue = false

            lock.lock()
            guard !stopped, let currentPeer = peers[peerID], currentPeer.generation == activeGeneration else {
                lock.unlock()
                return sentCount
            }
            var stats = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
            let finish = currentPeer.outbox.finishWrite(token: token,
                                                        chunkLength: chunk.count,
                                                        result: writeResult,
                                                        stats: &stats)
            statsByPeer[peerID] = stats
            switch finish {
            case .accepted(let cb):
                completedCallback = cb
                sentCount += 1
                shouldContinue = true
            case .backpressured:
                let ev = MatchRoomMultilinkBLEBridgeEvent.backpressureObserved(peerID: peerID)
                eventBuffer.append(ev)
                backpressureEvent = (ev, eventCallback)
                // 若在 writeFragment 返回前对端已同步触发 readyToWrite，允许继续冲刷避免丢唤醒。
                shouldContinue = !currentPeer.outbox.waitingWriteReady
            case .unavailable:
                unavailableDrop = removePeerLocked(peerID, reason: .writeUnavailable, closeDriver: true)
                shouldContinue = false
            case .ignored:
                shouldContinue = false
            }
            lock.unlock()

            completedCallback?(.completed)
            if let (ev, cb) = backpressureEvent { cb?(ev) }
            if let unavailableDrop { executeDropCleanup(unavailableDrop) }
            if !shouldContinue { break }
        }
        return sentCount
    }

    private func removePeerLocked(_ peerID: MatchRoomBluetoothPeerID,
                                  reason: MatchRoomMultilinkBLEPeerDropReason,
                                  closeDriver: Bool) -> DropCleanup? {
        guard let removed = peers.removeValue(forKey: peerID) else { return nil }
        let writeCompletions = removed.outbox.drainAllCompletions()
        let onClose = removed.connection?.markClosedAndTakeOnClose()

        var stats = statsByPeer[peerID] ?? MatchRoomMultilinkBLELinkStats()
        switch reason {
        case .peerDisconnected, .replaced, .stopped:
            stats.disconnects &+= 1
        case .sendStalled:
            stats.stallDrops &+= 1
        default:
            stats.faultDrops &+= 1
        }
        statsByPeer[peerID] = stats

        let event = MatchRoomMultilinkBLEBridgeEvent.peerDropped(
            peerID: peerID, generation: removed.generation, reason: reason
        )
        eventBuffer.append(event)
        return DropCleanup(peerID: peerID,
                           reason: reason,
                           closeDriver: closeDriver,
                           onClose: onClose,
                           writeCompletions: writeCompletions,
                           event: event,
                           eventCallback: eventCallback)
    }

    private func executeDropCleanup(_ cleanup: DropCleanup) {
        cleanup.eventCallback?(cleanup.event)
        let reasonText = cleanup.reason.description
        cleanup.onClose?(reasonText)
        for completion in cleanup.writeCompletions {
            completion(.failed(reasonText))
        }
        if cleanup.closeDriver {
            driver.closeLink(cleanup.peerID)
        }
    }

    private func resolve(_ now: TimeInterval?) -> TimeInterval {
        guard let now, now.isFinite else { return clock.now() }
        return now
    }
}
