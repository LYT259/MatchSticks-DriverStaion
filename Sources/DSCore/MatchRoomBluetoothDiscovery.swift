import Foundation

// MARK: - 联机练习房间蓝牙 6 码发现与 RoomMeta 编解码（ADR-0030 §5）
//
// 三平台共同支持的可连接 BLE 广播载体只有 Primary 128-bit Service UUID（Legacy 31B 广播内占 21B）：
//   - 方向 A（房主 = Peripheral）：UUIDv5(MSRM_BLE_NS, "msrm-ble-v1:" + roomCode)
//   - 方向 B（房主 = Central）   ：UUIDv5(MSRM_BLE_NS, "msrm-ble-v1-member:" + roomCode)
// 两种拓扑使用独立前缀，互不碰撞；6 位房间码原样保留前导零。
//
// 安全边界：
//   - 本文件属发现层，静态守卫禁止接触任何重连凭证、房间标识、房间帧或房间状态机；
//   - 广播包与 RoomMeta 仅用于定位对端与展示名称，绝不含重连凭证或房间标识；
//   - 仅 import Foundation，零平台 API，三平台逐字节确定一致。

/// BLE 物理主从拓扑方向（与上层房主 / 成员权威角色解耦）。
public enum MatchRoomBluetoothTopology: UInt8, Sendable, Hashable, CaseIterable {
    /// 方向 A：房主 = Peripheral（广播服务），成员 = Central（按码扫描并连入）。
    case hostPeripheral = 0
    /// 方向 B：房主 = Central（按码扫描并拉入），成员 = Peripheral（广播服务等待拉入）。
    case hostCentral = 1
}

/// 确定性 128-bit UUID（RFC 4122 大端网络字节序，跨平台固定小写文本格式）。
public struct MatchRoomBluetoothUUID: Sendable, Hashable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == 16 else { return nil }
        self.bytes = bytes
    }

    public init?(uuidString: String) {
        let chars = Array(uuidString.utf8)
        guard chars.count == 36,
              chars[8] == 0x2D, chars[13] == 0x2D, chars[18] == 0x2D, chars[23] == 0x2D else {
            return nil
        }
        var hexNibbles: [UInt8] = []
        hexNibbles.reserveCapacity(32)
        for (idx, byte) in chars.enumerated() {
            if idx == 8 || idx == 13 || idx == 18 || idx == 23 { continue }
            guard let nibble = Self.hexValue(byte) else { return nil }
            hexNibbles.append(nibble)
        }
        var raw = [UInt8](repeating: 0, count: 16)
        for index in 0..<16 {
            raw[index] = (hexNibbles[index * 2] << 4) | hexNibbles[index * 2 + 1]
        }
        self.bytes = raw
    }

    /// BLE AD Structure 使用的小端 16 字节序。
    public var littleEndianBytes: [UInt8] { Array(bytes.reversed()) }

    /// 标准小写 RFC 4122 文本表示（8-4-4-4-12）。
    public var uuidString: String {
        var out = String()
        out.reserveCapacity(36)
        let hex: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7",
                                "8", "9", "a", "b", "c", "d", "e", "f"]
        for (index, byte) in bytes.enumerated() {
            if index == 4 || index == 6 || index == 8 || index == 10 { out.append("-") }
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 0x0F)])
        }
        return out
    }

    public var description: String { uuidString }

    /// RFC 4122 §4.3 UUIDv5（SHA-1），纯 Swift 跨平台确定实现。
    public static func v5(namespace: MatchRoomBluetoothUUID, name: String) -> MatchRoomBluetoothUUID {
        var input = Data(capacity: 16 + name.utf8.count)
        input.append(contentsOf: namespace.bytes)
        input.append(contentsOf: name.utf8)
        let hash = SHA1.digest(input)
        var raw = [UInt8](hash.prefix(16))
        // Version 5 (0101xxxx)
        raw[6] = (raw[6] & 0x0F) | 0x50
        // RFC 4122 Variant (10xxxxxx)
        raw[8] = (raw[8] & 0x3F) | 0x80
        return MatchRoomBluetoothUUID(verified: raw)
    }

    private init(verified bytes: [UInt8]) {
        self.bytes = bytes
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}

public enum MatchRoomBluetoothMetaError: Error, Sendable, Hashable, CustomStringConvertible {
    case truncated
    case tooLarge(Int)
    case unsupportedVersion(UInt8)
    case reservedFlagsSet(UInt8)
    case invalidNameLength(Int)
    case invalidUTF8
    case invalidDisplayName
    case trailingBytes

    public var description: String {
        switch self {
        case .truncated: return "truncated RoomMeta"
        case .tooLarge(let size): return "RoomMeta too large (\(size) bytes)"
        case .unsupportedVersion(let version): return "unsupported RoomMeta version \(version)"
        case .reservedFlagsSet(let flags): return "RoomMeta reserved flags set (0x\(String(flags, radix: 16)))"
        case .invalidNameLength(let length): return "invalid RoomMeta display name length \(length)"
        case .invalidUTF8: return "RoomMeta display name is not valid UTF-8"
        case .invalidDisplayName: return "RoomMeta display name violates display name rules"
        case .trailingBytes: return "RoomMeta contains trailing bytes"
        }
    }
}

public enum MatchRoomBluetoothMetaEncodeError: Error, Sendable, Hashable, CustomStringConvertible {
    case unsupportedVersion(UInt8)
    case invalidDisplayName

    public var description: String {
        switch self {
        case .unsupportedVersion(let version): return "unsupported RoomMeta version \(version)"
        case .invalidDisplayName: return "invalid RoomMeta display name"
        }
    }
}

/// GATT 只读特征 `RoomMeta` 载荷：version (1B) + flags (1B) + nameLen (1B) + displayName (1..32B)，最长 35B。
/// 绝不包含重连凭证、房间标识、明文房间码或队号。
public struct MatchRoomBluetoothMeta: Sendable, Hashable {
    public static let currentVersion: UInt8 = 1
    public static let headerSize = 3
    public static let maxEncodedSize = headerSize + MatchRoomText.maxNameBytes
    public static let topologyBitMask: UInt8 = 0x01
    public static let reservedFlagsMask: UInt8 = 0xFE

    public let version: UInt8
    public let topology: MatchRoomBluetoothTopology
    public let displayName: String

    public init(topology: MatchRoomBluetoothTopology, displayName: String,
                version: UInt8 = MatchRoomBluetoothMeta.currentVersion) {
        self.version = version
        self.topology = topology
        self.displayName = displayName
    }

    public var isWellFormed: Bool {
        version == Self.currentVersion && MatchRoomText.isValidName(displayName)
    }

    public func encode() throws -> Data {
        guard version == Self.currentVersion else {
            throw MatchRoomBluetoothMetaEncodeError.unsupportedVersion(version)
        }
        guard MatchRoomText.isValidName(displayName) else {
            throw MatchRoomBluetoothMetaEncodeError.invalidDisplayName
        }
        let nameUTF8 = Array(displayName.utf8)
        var writer = ByteWriter()
        writer.u8(version)
        writer.u8(topology.rawValue & Self.topologyBitMask)
        writer.u8(UInt8(nameUTF8.count))
        writer.bytes(nameUTF8)
        return writer.data
    }

    public static func decode(_ data: Data) -> Result<MatchRoomBluetoothMeta, MatchRoomBluetoothMetaError> {
        if data.count > maxEncodedSize {
            return .failure(.tooLarge(data.count))
        }
        guard data.count >= headerSize else {
            return .failure(.truncated)
        }
        let bytes = [UInt8](data)
        let version = bytes[0]
        guard version == currentVersion else {
            return .failure(.unsupportedVersion(version))
        }
        let flags = bytes[1]
        guard (flags & reservedFlagsMask) == 0 else {
            return .failure(.reservedFlagsSet(flags))
        }
        guard let topology = MatchRoomBluetoothTopology(rawValue: flags & topologyBitMask) else {
            return .failure(.reservedFlagsSet(flags))
        }
        let nameLen = Int(bytes[2])
        guard (1...MatchRoomText.maxNameBytes).contains(nameLen) else {
            return .failure(.invalidNameLength(nameLen))
        }
        let expectedSize = headerSize + nameLen
        guard bytes.count >= expectedSize else {
            return .failure(.truncated)
        }
        guard bytes.count == expectedSize else {
            return .failure(.trailingBytes)
        }
        let nameBytes = Array(bytes[headerSize..<expectedSize])
        guard let decoded = MatchRoomText.decodeName(nameBytes) else {
            return .failure(.invalidUTF8)
        }
        guard MatchRoomText.isValidName(decoded) else {
            return .failure(.invalidDisplayName)
        }
        return .success(MatchRoomBluetoothMeta(topology: topology, displayName: decoded, version: version))
    }
}

/// 6 位房间码派生 128-bit Service UUID 与 Legacy 31B 广播 AD 编码工具。
public enum MatchRoomBluetoothDiscovery {
    public static let version: UInt8 = 1
    public static let legacyAdvertisementMaxBytes = 31
    /// Flags (3B) + Complete List of 128-bit Service UUIDs (2B + 16B) = 21B。
    public static let legacyAdvertisementSize = 21

    /// 固定命名空间 `MSRM_BLE_NS`（ADR-0030 §5）。
    public static let namespaceUUID = MatchRoomBluetoothUUID(uuidString: "bd0a2b60-7313-5793-bc25-f069ae47b733")!
    public static let roomMetaCharacteristicUUID = MatchRoomBluetoothUUID(uuidString: "0747efea-4b19-54f9-b3ab-2bb920583bd7")!
    public static let clientToHostCharacteristicUUID = MatchRoomBluetoothUUID(uuidString: "cebee21d-d5c2-5167-8b69-ba2e5e371e6e")!
    public static let hostToClientCharacteristicUUID = MatchRoomBluetoothUUID(uuidString: "e0c5a347-f201-5904-9d13-6455bf5911b3")!

    public static let hostPeripheralPrefix = "msrm-ble-v1:"
    public static let hostCentralPrefix = "msrm-ble-v1-member:"

    /// 6 位房间码按拓扑前缀派生 128-bit Service UUID（前导零原样参与哈希）。
    public static func serviceUUID(for code: MatchRoomCode,
                                   topology: MatchRoomBluetoothTopology) -> MatchRoomBluetoothUUID {
        let prefix = topology == .hostPeripheral ? hostPeripheralPrefix : hostCentralPrefix
        return MatchRoomBluetoothUUID.v5(namespace: namespaceUUID, name: prefix + code.rawValue)
    }

    /// 构造标准 Legacy 31B BLE 广播 AD 数据（实际仅占 21B）。
    public static func encodeLegacyAdvertisement(serviceUUID: MatchRoomBluetoothUUID) -> Data {
        var ad = Data(capacity: legacyAdvertisementSize)
        // AD Structure 1: Flags (len=2, type=0x01, value=0x06 LE General Discoverable | BR/EDR Not Supported)
        ad.append(contentsOf: [0x02, 0x01, 0x06])
        // AD Structure 2: Complete List of 128-bit Service UUIDs (len=17, type=0x07, value=16B little-endian UUID)
        ad.append(contentsOf: [0x11, 0x07])
        ad.append(contentsOf: serviceUUID.littleEndianBytes)
        return ad
    }

    /// 严格解析 Legacy 31B BLE 广播 AD 数据中的 Complete 128-bit Service UUID。
    public static func decodeLegacyAdvertisementServiceUUID(_ adData: Data) -> MatchRoomBluetoothUUID? {
        guard !adData.isEmpty, adData.count <= legacyAdvertisementMaxBytes else { return nil }
        let bytes = [UInt8](adData)
        var index = 0
        var found: MatchRoomBluetoothUUID?
        while index < bytes.count {
            let length = Int(bytes[index])
            if length == 0 { break }
            let structureEnd = index + 1 + length
            guard structureEnd <= bytes.count, length >= 1 else { return nil }
            let adType = bytes[index + 1]
            let valueStart = index + 2
            let valueLength = length - 1
            if adType == 0x07 {
                guard valueLength == 16 else { return nil }
                let leBytes = Array(bytes[valueStart..<structureEnd])
                found = MatchRoomBluetoothUUID(bytes: Array(leBytes.reversed()))
            }
            index = structureEnd
        }
        return found
    }
}
