import Foundation

public enum MatchRoomMultilinkDiscoveryDecodeError: Error, Hashable, Sendable {
    case notADiscoveryPacket
    case tooSmall
    case tooLarge(Int)
    case truncated
    case trailingBytes
    case unsupportedVersion(UInt8)
    case unknownKind(UInt8)
    case checksumMismatch
    case invalidField(String)
}

public enum MatchRoomMultilinkDiscoveryEncodeError: Error, Hashable, Sendable {
    case zeroPort
    case invalidHostName
    case invalidCapabilities
}

public enum MatchRoomMultilinkDiscoveryPacket: Hashable, Sendable {
    public static let version: UInt8 = 2
    public static let maxPayloadSize = 8 + 6 + 2 + 1 + 1 + MatchRoomText.maxNameBytes
    public static let maxDatagramSize = 8 + maxPayloadSize + 4

    case query(nonce: UInt64, roomCode: MatchRoomCode, capabilities: MatchRoomMultilinkProtocol.Capabilities)
    case response(nonce: UInt64, roomCode: MatchRoomCode, port: UInt16, hostName: String,
                  capabilities: MatchRoomMultilinkProtocol.Capabilities)

    public func encode() throws -> Data {
        var writer = ByteWriter()
        writer.bytes(Array("MSRD".utf8))
        writer.u8(Self.version)
        var body = ByteWriter()
        switch self {
        case .query(let nonce, let code, let capabilities):
            guard capabilities.isKnown else { throw MatchRoomMultilinkDiscoveryEncodeError.invalidCapabilities }
            writer.u8(1)
            body.msrmV2U64(nonce)
            body.bytes(Array(code.rawValue.utf8))
            body.u8(capabilities.rawValue)
        case .response(let nonce, let code, let port, let hostName, let capabilities):
            guard port != 0 else { throw MatchRoomMultilinkDiscoveryEncodeError.zeroPort }
            guard MatchRoomText.isValidName(hostName) else {
                throw MatchRoomMultilinkDiscoveryEncodeError.invalidHostName
            }
            guard capabilities.isKnown else { throw MatchRoomMultilinkDiscoveryEncodeError.invalidCapabilities }
            writer.u8(2)
            body.msrmV2U64(nonce)
            body.bytes(Array(code.rawValue.utf8))
            body.u16be(port)
            body.u8(capabilities.rawValue)
            let name = Array(hostName.utf8)
            body.u8(UInt8(name.count))
            body.bytes(name)
        }
        writer.u16be(UInt16(body.data.count))
        writer.bytes(body.data)
        writer.u32be(CRC32C.checksum(writer.data))
        return writer.data
    }

    public static func decode(_ data: Data) -> Result<MatchRoomMultilinkDiscoveryPacket, MatchRoomMultilinkDiscoveryDecodeError> {
        let bytes = [UInt8](data.prefix(maxDatagramSize + 1))
        guard bytes.count <= maxDatagramSize else { return .failure(.tooLarge(bytes.count)) }
        guard bytes.count >= 12 else { return .failure(.tooSmall) }
        guard Array(bytes[0..<4]) == Array("MSRD".utf8) else { return .failure(.notADiscoveryPacket) }
        guard bytes[4] == version else { return .failure(.unsupportedVersion(bytes[4])) }
        let declared = Int(bytes[6]) << 8 | Int(bytes[7])
        guard declared <= maxPayloadSize else { return .failure(.tooLarge(declared)) }
        let total = 8 + declared + 4
        guard bytes.count >= total else { return .failure(.truncated) }
        guard bytes.count == total else { return .failure(.trailingBytes) }
        let expected = UInt32(bytes[total - 4]) << 24 | UInt32(bytes[total - 3]) << 16
            | UInt32(bytes[total - 2]) << 8 | UInt32(bytes[total - 1])
        guard CRC32C.checksum(Array(bytes[0..<total - 4])) == expected else { return .failure(.checksumMismatch) }
        let payload = Array(bytes[8..<8 + declared])

        func code() -> MatchRoomCode? {
            guard payload.count >= 14 else { return nil }
            return MatchRoomCode(String(decoding: payload[8..<14], as: UTF8.self))
        }
        func capabilities(_ raw: UInt8) -> MatchRoomMultilinkProtocol.Capabilities? {
            let value = MatchRoomMultilinkProtocol.Capabilities(rawValue: raw)
            return value.isKnown ? value : nil
        }
        func nonce() -> UInt64 {
            payload[0..<8].reduce(0) { $0 << 8 | UInt64($1) }
        }

        switch bytes[5] {
        case 1:
            guard payload.count >= 15 else { return .failure(.truncated) }
            guard payload.count == 15 else { return .failure(.trailingBytes) }
            guard let roomCode = code(), let caps = capabilities(payload[14]) else {
                return .failure(.invalidField("query"))
            }
            return .success(.query(nonce: nonce(), roomCode: roomCode, capabilities: caps))
        case 2:
            guard payload.count >= 18 else { return .failure(.truncated) }
            guard let roomCode = code(), let caps = capabilities(payload[16]) else {
                return .failure(.invalidField("response"))
            }
            let port = UInt16(payload[14]) << 8 | UInt16(payload[15])
            guard port != 0 else { return .failure(.invalidField("port")) }
            let nameLength = Int(payload[17])
            guard (1...MatchRoomText.maxNameBytes).contains(nameLength) else {
                return .failure(.invalidField("hostName"))
            }
            guard payload.count >= 18 + nameLength else { return .failure(.truncated) }
            guard payload.count == 18 + nameLength else { return .failure(.trailingBytes) }
            guard let name = MatchRoomText.decodeName(Array(payload[18...])), MatchRoomText.isValidName(name) else {
                return .failure(.invalidField("hostName"))
            }
            return .success(.response(nonce: nonce(), roomCode: roomCode, port: port,
                                      hostName: name, capabilities: caps))
        default:
            return .failure(.unknownKind(bytes[5]))
        }
    }
}

public enum MatchRoomMultilinkBluetoothMetaEncodeError: Error, Hashable, Sendable {
    case unsupportedVersion(UInt8)
    case invalidDisplayName
    case invalidCapabilities
}

public struct MatchRoomMultilinkBluetoothMeta: Hashable, Sendable {
    public static let currentVersion: UInt8 = 2
    public static let headerSize = 3
    public static let maxEncodedSize = headerSize + MatchRoomText.maxNameBytes
    public let version: UInt8
    public let topology: MatchRoomBluetoothTopology
    public let displayName: String
    public let capabilities: MatchRoomMultilinkProtocol.Capabilities

    public init(topology: MatchRoomBluetoothTopology, displayName: String,
                capabilities: MatchRoomMultilinkProtocol.Capabilities, version: UInt8 = currentVersion) {
        self.version = version
        self.topology = topology
        self.displayName = displayName
        self.capabilities = capabilities
    }

    public func encode() throws -> Data {
        guard version == Self.currentVersion else {
            throw MatchRoomMultilinkBluetoothMetaEncodeError.unsupportedVersion(version)
        }
        guard MatchRoomText.isValidName(displayName) else {
            throw MatchRoomMultilinkBluetoothMetaEncodeError.invalidDisplayName
        }
        guard capabilities.isKnown else { throw MatchRoomMultilinkBluetoothMetaEncodeError.invalidCapabilities }
        let name = Array(displayName.utf8)
        var writer = ByteWriter()
        writer.u8(version)
        writer.u8(topology.rawValue | (capabilities.rawValue << 1))
        writer.u8(UInt8(name.count))
        writer.bytes(name)
        return writer.data
    }

    public static func decode(_ data: Data) -> Result<MatchRoomMultilinkBluetoothMeta, MatchRoomBluetoothMetaError> {
        guard data.count <= maxEncodedSize else { return .failure(.tooLarge(data.count)) }
        guard data.count >= headerSize else { return .failure(.truncated) }
        let bytes = [UInt8](data)
        guard bytes[0] == currentVersion else { return .failure(.unsupportedVersion(bytes[0])) }
        let flags = bytes[1]
        guard flags & 0xF0 == 0 else { return .failure(.reservedFlagsSet(flags)) }
        guard let topology = MatchRoomBluetoothTopology(rawValue: flags & 1) else {
            return .failure(.reservedFlagsSet(flags))
        }
        let capabilities = MatchRoomMultilinkProtocol.Capabilities(rawValue: (flags >> 1) & 0x07)
        let nameLength = Int(bytes[2])
        guard (1...MatchRoomText.maxNameBytes).contains(nameLength) else {
            return .failure(.invalidNameLength(nameLength))
        }
        let total = headerSize + nameLength
        guard bytes.count >= total else { return .failure(.truncated) }
        guard bytes.count == total else { return .failure(.trailingBytes) }
        guard let name = MatchRoomText.decodeName(Array(bytes[headerSize..<total])) else {
            return .failure(.invalidUTF8)
        }
        guard MatchRoomText.isValidName(name) else { return .failure(.invalidDisplayName) }
        return .success(MatchRoomMultilinkBluetoothMeta(topology: topology, displayName: name,
                                                        capabilities: capabilities))
    }
}

public enum MatchRoomMultilinkBluetoothDiscovery {
    public static let hostPeripheralPrefix = "msrm-ble-v2:"
    public static let hostCentralPrefix = "msrm-ble-v2-member:"

    public static func serviceUUID(for code: MatchRoomCode,
                                   topology: MatchRoomBluetoothTopology) -> MatchRoomBluetoothUUID {
        let prefix = topology == .hostPeripheral ? hostPeripheralPrefix : hostCentralPrefix
        return MatchRoomBluetoothUUID.v5(namespace: MatchRoomBluetoothDiscovery.namespaceUUID,
                                         name: prefix + code.rawValue)
    }
}
