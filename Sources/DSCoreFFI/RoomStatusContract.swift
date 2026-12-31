import Foundation
import DSCore

// MARK: - ADR-0031 P5：联机练习房间版本化只读状态契约（schemaVersion = 2）
//
// 本文件只承载只读展示与诊断契约、本机设备身份/系统版本探测、以及 v1 / v2 状态投影：
// - UInt64 与 128-bit 标识一律编码为十进制或规范小写 UUID 字符串，避免 JavaScript IEEE-754 精度丢失。
// - memberID / localMemberID / peerMemberID / originMemberID 均为 UInt32 JSON 数字。
// - 所有未知、缺失或过期字段保留明确语义，严禁根据设备名称猜测操作系统，严禁把房间在线推成机器人已连接，
//   严禁在房主心跳/状态过期后继续保持远端在线或输出 Ready，严禁提供远程复位/清除急停/强制使能字段。

/// 十进制无符号 64 位整数字符串的严格校验与格式化（跨 Swift / Rust / JS 无损传递）。
public enum RoomUInt64Decimal {
    public static func encode(_ value: UInt64) -> String {
        String(value)
    }

    /// 严格解析规范十进制 UInt64 字符串：仅允许 ASCII 数字，除 `"0"` 外不允许前导零，不允许正负号或空白。
    public static func parse(_ text: String) -> UInt64? {
        guard !text.isEmpty else { return nil }
        if text.count > 1 && text.first == "0" { return nil }
        guard text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return UInt64(text)
    }
}

/// 规范小写 UUID 字符串校验（用于本机持久随机安装标识 `deviceID`）。
public enum RoomDeviceIDValidator {
    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 36, let parsed = UUID(uuidString: trimmed) else { return nil }
        return parsed.uuidString.lowercased()
    }
}

/// 操作系统信息（本机实测或对端自报；未知字段保持 `unknown` / `null`，绝不凭名称猜测）。
public struct RoomViewOS: Codable, Equatable, Sendable {
    public static let unknown = RoomViewOS(family: "unknown", version: nil, distribution: nil)

    /// 枚举值："macOS" | "windows" | "linux" | "unknown"
    public var family: String
    /// 实际系统版本号（如 "26.2"、"10.0.22631"、"24.04"），无法确认时为 nil。
    public var version: String?
    /// Linux 发行版标识（仅来自 `/etc/os-release` 等明确来源，如 "ubuntu"），其他平台或未知时为 nil。
    public var distribution: String?

    public init(family: String, version: String? = nil, distribution: String? = nil) {
        self.family = family
        self.version = version
        self.distribution = distribution
    }

    private enum CodingKeys: String, CodingKey {
        case family, version, distribution
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(family, forKey: .family)
        try container.encode(version, forKey: .version)
        try container.encode(distribution, forKey: .distribution)
    }
}

/// 成员设备身份与显示信息。
public struct RoomViewDevice: Codable, Equatable, Sendable {
    /// 安装级持久随机 UUID（小写）；严禁使用 MAC、硬件序列号、重连凭证或队号。远端未上报时为 nil。
    public var deviceID: String?
    public var displayName: String
    public var os: RoomViewOS

    public init(deviceID: String?, displayName: String, os: RoomViewOS) {
        self.deviceID = RoomDeviceIDValidator.normalize(deviceID)
        self.displayName = displayName
        self.os = os
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, displayName, os
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(deviceID, forKey: .deviceID)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(os, forKey: .os)
    }
}

/// 成员在房间中的在线状态与证据来源。
public struct RoomViewPresence: Codable, Equatable, Sendable {
    /// "online" | "offline" | "unknown"
    public var state: String
    /// "localDirect" | "freshHeartbeat" | "hostReport" | "staleReport" | "unavailable"
    public var evidence: String
    /// 状态最近更新时刻（十进制 UInt64 毫秒字符串），未知时为 nil。
    public var updatedAtMs: String?
    /// 证据是否已过期（房主失联或心跳新鲜度超时后为 true，且 state 必须退化为 "unknown"）。
    public var stale: Bool

    public init(state: String, evidence: String, updatedAtMs: String? = nil, stale: Bool = false) {
        self.state = state
        self.evidence = evidence
        self.updatedAtMs = updatedAtMs
        self.stale = stale
    }

    private enum CodingKeys: String, CodingKey {
        case state, evidence, updatedAtMs, stale
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state, forKey: .state)
        try container.encode(evidence, forKey: .evidence)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        try container.encode(stale, forKey: .stale)
    }
}

/// 一条已建立或正在追踪的电脑间房间路径（仅真实路径，绝不虚构星形拓扑中不存在的成员直连）。
public struct RoomViewLink: Codable, Equatable, Sendable {
    /// 对端成员号（UInt32）。
    public var peerMemberID: UInt32
    /// "ethernet" | "wifi" | "bluetooth" | "lan"
    public var kind: String
    /// "available" | "connecting" | "down" | "protocolConflict"
    public var state: String
    /// 链路状态最近更新时刻（十进制 UInt64 毫秒字符串）。
    public var updatedAtMs: String?
    public var stale: Bool

    public init(peerMemberID: UInt32, kind: String, state: String, updatedAtMs: String? = nil, stale: Bool = false) {
        self.peerMemberID = peerMemberID
        self.kind = kind
        self.state = state
        self.updatedAtMs = updatedAtMs
        self.stale = stale
    }

    private enum CodingKeys: String, CodingKey {
        case peerMemberID, kind, state, updatedAtMs, stale
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(peerMemberID, forKey: .peerMemberID)
        try container.encode(kind, forKey: .kind)
        try container.encode(state, forKey: .state)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        try container.encode(stale, forKey: .stale)
    }
}

/// 成员机器人独立连接状态（与房间链路完全解耦）。
public struct RoomViewRobot: Codable, Equatable, Sendable {
    /// "connected" | "disconnected" | "unknown"
    public var connection: String
    /// "ethernet" | "wifi" | "unknown"
    public var linkKind: String
    /// "localDirect" | "hostReport" | "staleReport" | "unavailable"
    public var evidence: String
    /// 最近观测时刻（十进制 UInt64 毫秒字符串）。
    public var updatedAtMs: String?
    public var stale: Bool

    public init(connection: String, linkKind: String, evidence: String, updatedAtMs: String? = nil, stale: Bool = false) {
        self.connection = connection
        self.linkKind = linkKind
        self.evidence = evidence
        self.updatedAtMs = updatedAtMs
        self.stale = stale
    }

    private enum CodingKeys: String, CodingKey {
        case connection, linkKind, evidence, updatedAtMs, stale
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connection, forKey: .connection)
        try container.encode(linkKind, forKey: .linkKind)
        try container.encode(evidence, forKey: .evidence)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        try container.encode(stale, forKey: .stale)
    }
}

/// 成员急停只读状态。仅反映已核实事实或带新鲜度的安全报告，无远程清除或复位语义。
public struct RoomViewEmergency: Codable, Equatable, Sendable {
    /// "latched" | "notLatched" | "unknown"
    public var state: String
    /// "localDirect" | "hostReport" | "staleReport" | "unavailable"
    public var evidence: String
    /// 触发该急停事件的发起成员号（UInt32），未知或无事件时为 nil。
    public var originMemberID: UInt32?
    /// 发起端急停事件序号（十进制 UInt64 字符串），未知或无事件时为 nil。
    public var incidentSequence: String?
    /// 最近状态/报告更新时刻（十进制 UInt64 毫秒字符串）。
    public var updatedAtMs: String?
    /// 远端报告是否已过期。
    public var stale: Bool
    /// 过期前最后已知的急停状态（"latched" | "notLatched" | nil），便于区分“最后已知状态已过期”与“从未获知”。
    public var lastKnownState: String?

    public init(
        state: String,
        evidence: String,
        originMemberID: UInt32? = nil,
        incidentSequence: String? = nil,
        updatedAtMs: String? = nil,
        stale: Bool = false,
        lastKnownState: String? = nil
    ) {
        self.state = state
        self.evidence = evidence
        self.originMemberID = originMemberID
        self.incidentSequence = incidentSequence
        self.updatedAtMs = updatedAtMs
        self.stale = stale
        self.lastKnownState = lastKnownState
    }

    private enum CodingKeys: String, CodingKey {
        case state, evidence, originMemberID, incidentSequence, updatedAtMs, stale, lastKnownState
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state, forKey: .state)
        try container.encode(evidence, forKey: .evidence)
        try container.encode(originMemberID, forKey: .originMemberID)
        try container.encode(incidentSequence, forKey: .incidentSequence)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        try container.encode(stale, forKey: .stale)
        try container.encode(lastKnownState, forKey: .lastKnownState)
    }
}

/// 房间中的单个成员只读视图。
public struct RoomViewMember: Codable, Equatable, Sendable {
    public var memberID: UInt32
    public var device: RoomViewDevice
    public var isHost: Bool
    /// 0–5（红 1–3、蓝 1–3）；nil 表示未分配（v2 初始正常态，JSON 显式编码为 null）。
    public var station: Int?
    public var ready: Bool
    public var presence: RoomViewPresence
    public var roomLinks: [RoomViewLink]
    public var robot: RoomViewRobot
    public var emergency: RoomViewEmergency

    public init(
        memberID: UInt32,
        device: RoomViewDevice,
        isHost: Bool,
        station: Int?,
        ready: Bool,
        presence: RoomViewPresence,
        roomLinks: [RoomViewLink],
        robot: RoomViewRobot,
        emergency: RoomViewEmergency
    ) {
        self.memberID = memberID
        self.device = device
        self.isHost = isHost
        self.station = station
        self.ready = ready
        self.presence = presence
        self.roomLinks = roomLinks
        self.robot = robot
        self.emergency = emergency
    }

    private enum CodingKeys: String, CodingKey {
        case memberID, device, isHost, station, ready, presence, roomLinks, robot, emergency
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(memberID, forKey: .memberID)
        try container.encode(device, forKey: .device)
        try container.encode(isHost, forKey: .isHost)
        try container.encode(station, forKey: .station)
        try container.encode(ready, forKey: .ready)
        try container.encode(presence, forKey: .presence)
        try container.encode(roomLinks, forKey: .roomLinks)
        try container.encode(robot, forKey: .robot)
        try container.encode(emergency, forKey: .emergency)
    }
}

/// ADR-0031 P5 顶层只读状态契约（schemaVersion = 2）。
public struct RoomStateView: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public static let idle = RoomStateView(
        schemaVersion: currentSchemaVersion,
        roomID: nil,
        roomCode: nil,
        protocolVersion: "none",
        localMemberID: nil,
        revision: "0",
        source: "unavailable",
        updatedAtMs: nil,
        stale: false,
        members: []
    )

    public var schemaVersion: Int
    /// 房间唯一标识（十进制 UInt64 字符串），不在房间中时为 nil。
    public var roomID: String?
    /// 6 位数字房间码（保留前导零）。
    public var roomCode: String?
    /// JSON 键名 `"protocol"`："msrm-v1" | "msrm-v2" | "none"
    public var protocolVersion: String
    /// 本机成员号（UInt32），不在房间中时为 nil。
    public var localMemberID: UInt32?
    /// 权威状态修订号（十进制 UInt64 字符串）。
    public var revision: String
    /// 数据来源："v1Bridge" | "v2Authority" | "unavailable"
    public var source: String
    /// 视图最近更新时间（十进制 UInt64 毫秒字符串）。
    public var updatedAtMs: String?
    /// 整体权威状态是否已过期（例如房主失联、重连中保留旧快照或心跳新鲜度超期）。
    public var stale: Bool
    public var members: [RoomViewMember]

    public init(
        schemaVersion: Int = RoomStateView.currentSchemaVersion,
        roomID: String?,
        roomCode: String?,
        protocolVersion: String,
        localMemberID: UInt32?,
        revision: String,
        source: String,
        updatedAtMs: String?,
        stale: Bool,
        members: [RoomViewMember]
    ) {
        self.schemaVersion = schemaVersion
        self.roomID = roomID
        self.roomCode = roomCode
        self.protocolVersion = protocolVersion
        self.localMemberID = localMemberID
        self.revision = revision
        self.source = source
        self.updatedAtMs = updatedAtMs
        self.stale = stale
        self.members = members
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case roomID
        case roomCode
        case protocolVersion = "protocol"
        case localMemberID
        case revision
        case source
        case updatedAtMs
        case stale
        case members
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(roomID, forKey: .roomID)
        try container.encode(roomCode, forKey: .roomCode)
        try container.encode(protocolVersion, forKey: .protocolVersion)
        try container.encode(localMemberID, forKey: .localMemberID)
        try container.encode(revision, forKey: .revision)
        try container.encode(source, forKey: .source)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        try container.encode(stale, forKey: .stale)
        try container.encode(members, forKey: .members)
    }
}

// MARK: - 本机设备身份与实际操作系统识别（绝不凭名称猜测）

public enum RoomLocalDeviceIdentity {
    /// 生成规范小写随机 UUID v4。
    public static func generate() -> String {
        UUID().uuidString.lowercased()
    }

    /// 从指定路径加载或原子写入持久随机安装标识。
    /// 遇到符号链接、损坏内容或不可写路径时安全回退为内存随机 UUID，绝不跟随符号链接。
    public static func loadOrCreate(at url: URL, fileManager: FileManager = .default) -> String {
        if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
           let fileType = attrs[.type] as? FileAttributeType,
           fileType == .typeSymbolicLink {
            return generate()
        }
        if let existing = try? String(contentsOf: url, encoding: .utf8),
           let valid = RoomDeviceIDValidator.normalize(existing) {
            return valid
        }
        let created = generate()
        let dir = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            let payload = Data((created + "\n").utf8)
            let tmp = dir.appendingPathComponent(".room-device-id.\(UUID().uuidString).tmp")
            try payload.write(to: tmp)
            do {
                #if os(Windows)
                // swift-foundation 在 Windows 上调用 linkItem 实际创建符号链接，删掉 tmp 后会悬空；
                // 直接走 moveItem 发布普通文件（目标已存在时抛错进入下方并发重读/损坏恢复逻辑）。
                try fileManager.moveItem(at: tmp, to: url)
                return created
                #else
                try fileManager.linkItem(at: tmp, to: url)
                try? fileManager.removeItem(at: tmp)
                return created
                #endif
            } catch {
                // 并发写入优先重读合法文件；遇到符号链接立即中止且不跟随。
                if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                   let fileType = attrs[.type] as? FileAttributeType,
                   fileType == .typeSymbolicLink {
                    try? fileManager.removeItem(at: tmp)
                    return created
                }
                if let reread = try? String(contentsOf: url, encoding: .utf8),
                   let valid = RoomDeviceIDValidator.normalize(reread) {
                    try? fileManager.removeItem(at: tmp)
                    return valid
                }
                // Windows 上 linkItem 可能不受支持导致目标文件尚未创建；优先 moveItem 发布，
                // 若目标为损坏普通文件则直接覆盖写入。
                if !fileManager.fileExists(atPath: url.path) {
                    do {
                        try fileManager.moveItem(at: tmp, to: url)
                        return created
                    } catch {
                        try? fileManager.removeItem(at: tmp)
                        try payload.write(to: url)
                        return created
                    }
                }
                try? fileManager.removeItem(at: tmp)
                if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                   let fileType = attrs[.type] as? FileAttributeType,
                   fileType == .typeRegular {
                    try payload.write(to: url, options: .atomic)
                }
                return created
            }
        } catch {
            return created
        }
    }
}

public enum RoomLocalOSDetector {
    /// 采集当前宿主的实际操作系统与版本号；不根据主机名/设备名猜测，无法识别的字段保持 nil / "unknown"。
    public static func current() -> RoomViewOS {
        #if os(macOS)
        return fromMacOSVersion(ProcessInfo.processInfo.operatingSystemVersion)
        #elseif os(Linux)
        if let content = try? String(contentsOfFile: "/etc/os-release", encoding: .utf8) {
            return parseLinuxOSRelease(content)
        }
        return RoomViewOS(family: "linux", version: nil, distribution: nil)
        #elseif os(Windows)
        return fromWindowsVersion(ProcessInfo.processInfo.operatingSystemVersion)
        #else
        return .unknown
        #endif
    }

    public static func fromMacOSVersion(_ v: OperatingSystemVersion) -> RoomViewOS {
        guard v.majorVersion > 0 else {
            return RoomViewOS(family: "macOS", version: nil, distribution: nil)
        }
        let version: String
        if v.patchVersion > 0 {
            version = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        } else {
            version = "\(v.majorVersion).\(v.minorVersion)"
        }
        return RoomViewOS(family: "macOS", version: version, distribution: nil)
    }

    public static func fromWindowsVersion(_ v: OperatingSystemVersion) -> RoomViewOS {
        guard v.majorVersion > 0 else {
            return RoomViewOS(family: "windows", version: nil, distribution: nil)
        }
        let version = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        return RoomViewOS(family: "windows", version: version, distribution: nil)
    }

    /// 纯函数解析 Linux `/etc/os-release`：仅读取明确声明的 `ID` 与 `VERSION_ID`，缺失时保留 nil，绝不猜测。
    public static func parseLinuxOSRelease(_ content: String) -> RoomViewOS {
        var id: String?
        var versionID: String?
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty { continue }
            if key == "ID" {
                id = cleaned.lowercased()
            } else if key == "VERSION_ID" {
                versionID = cleaned
            }
        }
        return RoomViewOS(family: "linux", version: versionID, distribution: id)
    }
}

// MARK: - 本机只读观测与 v1 / v2 状态投影构造器

/// 由 CoreBridge 在锁内提供的只读本机机器人与本机急停观测（不触碰控制写入）。
public struct RoomLocalObservation: Equatable, Sendable {
    public var robotCommState: String
    public var localEstopLatched: Bool
    public var updatedAtMs: UInt64?

    public init(robotCommState: String, localEstopLatched: Bool, updatedAtMs: UInt64?) {
        self.robotCommState = robotCommState
        self.localEstopLatched = localEstopLatched
        self.updatedAtMs = updatedAtMs
    }
}

/// 供未来 v2 底层（对话 10 多路协议与汇聚器、对话 11 急停安全适配）直接接入 P5 状态契约的纯输入结构。
public struct RoomV2LinkInput: Equatable, Sendable {
    public enum Kind: String, Sendable { case ethernet, wifi, bluetooth, lan }
    public enum State: String, Sendable { case available, connecting, down, protocolConflict }

    public var peerMemberID: UInt32
    public var kind: Kind
    public var state: State
    public var updatedAtMs: UInt64?

    public init(peerMemberID: UInt32, kind: Kind, state: State, updatedAtMs: UInt64? = nil) {
        self.peerMemberID = peerMemberID
        self.kind = kind
        self.state = state
        self.updatedAtMs = updatedAtMs
    }
}

public struct RoomV2RobotInput: Equatable, Sendable {
    public enum Connection: String, Sendable { case connected, disconnected, unknown }
    public enum LinkKind: String, Sendable { case ethernet, wifi, unknown }

    public var connection: Connection
    public var linkKind: LinkKind
    public var updatedAtMs: UInt64?

    public init(connection: Connection, linkKind: LinkKind, updatedAtMs: UInt64? = nil) {
        self.connection = connection
        self.linkKind = linkKind
        self.updatedAtMs = updatedAtMs
    }
}

public struct RoomV2EmergencyInput: Equatable, Sendable {
    public enum State: String, Sendable { case latched, notLatched, unknown }

    public var state: State
    public var originMemberID: UInt32?
    public var incidentSequence: UInt64?
    public var updatedAtMs: UInt64?
    public var lastKnownState: State?

    public init(
        state: State,
        originMemberID: UInt32? = nil,
        incidentSequence: UInt64? = nil,
        updatedAtMs: UInt64? = nil,
        lastKnownState: State? = nil
    ) {
        self.state = state
        self.originMemberID = originMemberID
        self.incidentSequence = incidentSequence
        self.updatedAtMs = updatedAtMs
        self.lastKnownState = lastKnownState
    }
}

public struct RoomV2MemberInput: Equatable, Sendable {
    public enum PresenceState: String, Sendable { case online, offline, unknown }

    public var memberID: UInt32
    public var deviceID: String?
    public var displayName: String
    public var os: RoomViewOS
    public var station: AllianceStation?
    /// 房主权威确认的 Ready。成员端只在 `hostFresh` 为 true 时输出：房主证据失效后旧值不再代表当前状态。
    public var ready: Bool
    public var presenceState: PresenceState
    public var presenceUpdatedAtMs: UInt64?
    public var freshHeartbeat: Bool
    public var links: [RoomV2LinkInput]
    public var robot: RoomV2RobotInput?
    public var emergency: RoomV2EmergencyInput?
    /// 该远端成员自身的机器人 / 急停证据是否已过期（对端失联、presence 无法确认或报告超时）。
    /// 只对非本机成员生效：为 true 时机器人与急停输出 unknown + staleReport，并保留最后已知值；默认 false 保持原行为。
    public var remoteEvidenceStale: Bool

    public init(
        memberID: UInt32,
        deviceID: String?,
        displayName: String,
        os: RoomViewOS,
        station: AllianceStation?,
        ready: Bool,
        presenceState: PresenceState,
        presenceUpdatedAtMs: UInt64? = nil,
        freshHeartbeat: Bool = false,
        links: [RoomV2LinkInput] = [],
        robot: RoomV2RobotInput? = nil,
        emergency: RoomV2EmergencyInput? = nil,
        remoteEvidenceStale: Bool = false
    ) {
        self.memberID = memberID
        self.deviceID = deviceID
        self.displayName = displayName
        self.os = os
        self.station = station
        self.ready = ready
        self.presenceState = presenceState
        self.presenceUpdatedAtMs = presenceUpdatedAtMs
        self.freshHeartbeat = freshHeartbeat
        self.links = links
        self.robot = robot
        self.emergency = emergency
        self.remoteEvidenceStale = remoteEvidenceStale
    }
}

public struct RoomV2StateInput: Equatable, Sendable {
    public var roomID: UInt64
    /// 6 位房间码。P2 汇聚器只保留 roomID，调用方没有房间码来源时传空串，视图输出 null（不补造）。
    public var roomCode: String
    public var hostMemberID: UInt32
    public var localMemberID: UInt32
    public var revision: UInt64
    public var updatedAtMs: UInt64?
    /// 成员端观察到的房主新鲜度；房主端恒为 true。为 false 时所有远端在线/机器人/急停证据自动降级为 stale/unknown，
    /// 且任何成员（含本机）都不输出 Ready：Ready 是房主确认的状态，房主证据失效后旧值不再代表当前状态。
    public var hostFresh: Bool
    public var members: [RoomV2MemberInput]
    public var localObservation: RoomLocalObservation

    public init(
        roomID: UInt64,
        roomCode: String,
        hostMemberID: UInt32 = 1,
        localMemberID: UInt32,
        revision: UInt64,
        updatedAtMs: UInt64?,
        hostFresh: Bool,
        members: [RoomV2MemberInput],
        localObservation: RoomLocalObservation
    ) {
        self.roomID = roomID
        self.roomCode = roomCode
        self.hostMemberID = hostMemberID
        self.localMemberID = localMemberID
        self.revision = revision
        self.updatedAtMs = updatedAtMs
        self.hostFresh = hostFresh
        self.members = members
        self.localObservation = localObservation
    }
}

public enum RoomStateViewBuilder {
    /// 把真实运行中的 v1 房间状态投影为 ADR-0031 P5 只读状态契约（`protocol: "msrm-v1"`）。
    /// v1 不含远端设备 ID、远端系统版本、远端机器人状态、多路链路或全场急停，因此这些字段一律诚实保持 nil / unknown / unavailable。
    public static func buildFromV1(
        roomID: UInt64?,
        roomCode: String?,
        revision: UInt64,
        role: String,
        stage: String,
        link: String,
        localMemberID: UInt32?,
        localDeviceID: String,
        localOS: RoomViewOS,
        snapshot: MatchRoomSnapshot?,
        roomUpdatedAtMs: UInt64?,
        localObservation: RoomLocalObservation
    ) -> RoomStateView {
        guard role == "host" || role == "member", let snapshot else {
            return .idle
        }
        let hostStale = (role == "member") && (stage == "hostLost" || stage == "rejoining")
        let effectiveLocalID: UInt32 = localMemberID ?? (role == "host" ? MatchRoomMemberID.host.rawValue : 0)
        let hostID = snapshot.members.first(where: \.isHost)?.id.rawValue ?? MatchRoomMemberID.host.rawValue
        let roomUpdatedText = roomUpdatedAtMs.map(RoomUInt64Decimal.encode)
        // v1 桥接层已为首次本机观测前的状态补上房间时间，nil 表示没有可信的时间戳。
        let localObsText = localObservation.updatedAtMs.map(RoomUInt64Decimal.encode)

        let members: [RoomViewMember] = snapshot.members.map { member in
            let memberID = member.id.rawValue
            let isHost = member.isHost && memberID == hostID
            let isLocal = (effectiveLocalID > 0) && (memberID == effectiveLocalID)

            let device = RoomViewDevice(
                deviceID: isLocal ? localDeviceID : nil,
                displayName: member.name,
                os: isLocal ? localOS : .unknown
            )

            let presence: RoomViewPresence
            if isLocal {
                presence = RoomViewPresence(
                    state: "online",
                    evidence: "localDirect",
                    updatedAtMs: roomUpdatedText,
                    stale: false
                )
            } else if hostStale {
                // 房主状态过期时，远端在线状态必须及时退化为 unknown，绝不能继续保持绿色 online。
                presence = RoomViewPresence(
                    state: "unknown",
                    evidence: "staleReport",
                    updatedAtMs: roomUpdatedText,
                    stale: true
                )
            } else {
                presence = RoomViewPresence(
                    state: member.isConnected ? "online" : "offline",
                    evidence: "hostReport",
                    updatedAtMs: roomUpdatedText,
                    stale: false
                )
            }

            // v1 仅存在房主星形单链路（kind = "lan"）；严禁虚构以太网/Wi-Fi/蓝牙或成员间直连。
            let roomLinks: [RoomViewLink]
            if role == "host" {
                if isHost {
                    roomLinks = snapshot.members
                        .filter { $0.id.rawValue != hostID }
                        .map { peer in
                            RoomViewLink(
                                peerMemberID: peer.id.rawValue,
                                kind: "lan",
                                state: peer.isConnected ? "available" : "down",
                                updatedAtMs: roomUpdatedText,
                                stale: false
                            )
                        }
                } else {
                    roomLinks = [
                        RoomViewLink(
                            peerMemberID: hostID,
                            kind: "lan",
                            state: member.isConnected ? "available" : "down",
                            updatedAtMs: roomUpdatedText,
                            stale: false
                        )
                    ]
                }
            } else {
                // 成员端：星形拓扑中仅存在房主与各成员间的单链路，绝不虚构成员间直连。
                if isHost {
                    roomLinks = snapshot.members
                        .filter { $0.id.rawValue != hostID }
                        .map { peer in
                            let peerIsLocal = (effectiveLocalID > 0) && (peer.id.rawValue == effectiveLocalID)
                            let linkState: String
                            if peerIsLocal {
                                if stage == "hostLost" {
                                    linkState = "down"
                                } else if stage == "rejoining" || link == "connecting" || link == "waiting" {
                                    linkState = "connecting"
                                } else if link == "connected" && stage == "inRoom" {
                                    linkState = "available"
                                } else {
                                    linkState = "down"
                                }
                            } else {
                                linkState = hostStale ? "down" : (peer.isConnected ? "available" : "down")
                            }
                            return RoomViewLink(
                                peerMemberID: peer.id.rawValue,
                                kind: "lan",
                                state: linkState,
                                updatedAtMs: roomUpdatedText,
                                stale: hostStale
                            )
                        }
                } else if isLocal && memberID != hostID {
                    let linkState: String
                    if stage == "hostLost" {
                        linkState = "down"
                    } else if stage == "rejoining" || link == "connecting" || link == "waiting" {
                        linkState = "connecting"
                    } else if link == "connected" && stage == "inRoom" {
                        linkState = "available"
                    } else {
                        linkState = "down"
                    }
                    roomLinks = [
                        RoomViewLink(
                            peerMemberID: hostID,
                            kind: "lan",
                            state: linkState,
                            updatedAtMs: roomUpdatedText,
                            stale: hostStale
                        )
                    ]
                } else if memberID != hostID {
                    roomLinks = [
                        RoomViewLink(
                            peerMemberID: hostID,
                            kind: "lan",
                            state: hostStale ? "down" : (member.isConnected ? "available" : "down"),
                            updatedAtMs: roomUpdatedText,
                            stale: hostStale
                        )
                    ]
                } else {
                    roomLinks = []
                }
            }

            let robot: RoomViewRobot
            if isLocal {
                let conn = localObservation.robotCommState == "connected" ? "connected" : "disconnected"
                robot = RoomViewRobot(
                    connection: conn,
                    linkKind: "unknown",
                    evidence: "localDirect",
                    updatedAtMs: localObsText,
                    stale: false
                )
            } else {
                robot = RoomViewRobot(
                    connection: "unknown",
                    linkKind: "unknown",
                    evidence: hostStale ? "staleReport" : "unavailable",
                    updatedAtMs: hostStale ? roomUpdatedText : nil,
                    stale: hostStale
                )
            }

            let emergency: RoomViewEmergency
            if isLocal {
                let state = localObservation.localEstopLatched ? "latched" : "notLatched"
                emergency = RoomViewEmergency(
                    state: state,
                    evidence: "localDirect",
                    originMemberID: localObservation.localEstopLatched ? effectiveLocalID : nil,
                    incidentSequence: nil,
                    updatedAtMs: localObsText,
                    stale: false,
                    lastKnownState: state
                )
            } else {
                emergency = RoomViewEmergency(
                    state: "unknown",
                    evidence: hostStale ? "staleReport" : "unavailable",
                    originMemberID: nil,
                    incidentSequence: nil,
                    updatedAtMs: hostStale ? roomUpdatedText : nil,
                    stale: hostStale,
                    lastKnownState: nil
                )
            }

            return RoomViewMember(
                memberID: memberID,
                device: device,
                isHost: isHost,
                station: Int(member.station.rawValue),
                // 本机与其他成员的 Ready 都依赖房主的最新确认，旧快照只保留在状态机中。
                ready: !hostStale && member.isReady,
                presence: presence,
                roomLinks: roomLinks,
                robot: robot,
                emergency: emergency
            )
        }

        return RoomStateView(
            schemaVersion: RoomStateView.currentSchemaVersion,
            roomID: roomID.map(RoomUInt64Decimal.encode),
            roomCode: snapshot.roomCode.rawValue,
            protocolVersion: "msrm-v1",
            localMemberID: effectiveLocalID > 0 ? effectiveLocalID : nil,
            revision: RoomUInt64Decimal.encode(revision),
            source: "v1Bridge",
            updatedAtMs: roomUpdatedText,
            stale: hostStale,
            members: members
        )
    }

    /// 把 v2 多路/未分配/全场急停权威输入投影为 ADR-0031 P5 只读状态契约（`protocol: "msrm-v2"`）。
    /// 强制执行所有 ADR-0031 契约不变量：房主身份只认权威 hostMemberID、过期降级为 stale/unknown、
    /// 房主证据失效时不输出任何 Ready、不虚构星形拓扑外直连、不凭空伪造机器人连接、远端急停过期保留 lastKnownState 且不写“已解除”。
    public static func buildFromV2(_ input: RoomV2StateInput) -> RoomStateView {
        let localIsHost = (input.localMemberID == input.hostMemberID)
        let hostStale = !localIsHost && !input.hostFresh
        let roomUpdatedText = input.updatedAtMs.map(RoomUInt64Decimal.encode)
        let localObsText = input.localObservation.updatedAtMs.map(RoomUInt64Decimal.encode) ?? roomUpdatedText
        let validMemberIDs = Set(input.members.map(\.memberID))

        let members: [RoomViewMember] = input.members.map { member in
            let isHost = (member.memberID == input.hostMemberID)
            let isLocal = (member.memberID == input.localMemberID)
            // 远端证据过期分两层：房主整体失联（hostStale），或该成员自身失联 / 报告超期（remoteEvidenceStale）。
            let remoteEvidenceStale = !isLocal && (hostStale || member.remoteEvidenceStale)
            let device = RoomViewDevice(
                deviceID: member.deviceID,
                displayName: member.displayName,
                os: member.os
            )

            let memberPresenceUpdated = member.presenceUpdatedAtMs.map(RoomUInt64Decimal.encode) ?? roomUpdatedText
            let presence: RoomViewPresence
            if isLocal {
                presence = RoomViewPresence(
                    state: "online",
                    evidence: "localDirect",
                    updatedAtMs: memberPresenceUpdated,
                    stale: false
                )
            } else if hostStale {
                presence = RoomViewPresence(
                    state: "unknown",
                    evidence: "staleReport",
                    updatedAtMs: memberPresenceUpdated,
                    stale: true
                )
            } else {
                let evidence: String
                switch member.presenceState {
                case .online:
                    evidence = member.freshHeartbeat ? "freshHeartbeat" : "hostReport"
                case .offline:
                    evidence = "hostReport"
                case .unknown:
                    evidence = "unavailable"
                }
                presence = RoomViewPresence(
                    state: member.presenceState.rawValue,
                    evidence: evidence,
                    updatedAtMs: memberPresenceUpdated,
                    stale: false
                )
            }

            // 仅保留指向有效成员、非自环的真实已建立/追踪路径；房主失联时标记为 stale。
            let roomLinks: [RoomViewLink] = member.links
                .filter { $0.peerMemberID != member.memberID && validMemberIDs.contains($0.peerMemberID) }
                .map { link in
                    let linkState: String
                    if hostStale && !isLocal {
                        linkState = "down"
                    } else {
                        linkState = link.state.rawValue
                    }
                    return RoomViewLink(
                        peerMemberID: link.peerMemberID,
                        kind: link.kind.rawValue,
                        state: linkState,
                        updatedAtMs: link.updatedAtMs.map(RoomUInt64Decimal.encode) ?? roomUpdatedText,
                        stale: hostStale && !isLocal
                    )
                }

            let robot: RoomViewRobot
            if isLocal {
                let conn = input.localObservation.robotCommState == "connected" ? "connected" : "disconnected"
                let linkKind = member.robot?.linkKind.rawValue ?? "unknown"
                robot = RoomViewRobot(
                    connection: conn,
                    linkKind: conn == "connected" ? linkKind : "unknown",
                    evidence: "localDirect",
                    updatedAtMs: localObsText,
                    stale: false
                )
            } else if remoteEvidenceStale {
                robot = RoomViewRobot(
                    connection: "unknown",
                    linkKind: "unknown",
                    evidence: "staleReport",
                    updatedAtMs: member.robot?.updatedAtMs.map(RoomUInt64Decimal.encode) ?? roomUpdatedText,
                    stale: true
                )
            } else if let reported = member.robot {
                let evidence = reported.connection == .unknown ? "unavailable" : "hostReport"
                robot = RoomViewRobot(
                    connection: reported.connection.rawValue,
                    linkKind: reported.connection == .connected ? reported.linkKind.rawValue : "unknown",
                    evidence: evidence,
                    updatedAtMs: reported.updatedAtMs.map(RoomUInt64Decimal.encode) ?? roomUpdatedText,
                    stale: false
                )
            } else {
                robot = RoomViewRobot(
                    connection: "unknown",
                    linkKind: "unknown",
                    evidence: "unavailable",
                    updatedAtMs: nil,
                    stale: false
                )
            }

            let emergency: RoomViewEmergency
            if isLocal {
                let latched = input.localObservation.localEstopLatched || member.emergency?.state == .latched
                let state = latched ? "latched" : "notLatched"
                let origin = latched ? (member.emergency?.originMemberID ?? input.localMemberID) : nil
                let seq = latched ? member.emergency?.incidentSequence.map(RoomUInt64Decimal.encode) : nil
                emergency = RoomViewEmergency(
                    state: state,
                    evidence: "localDirect",
                    originMemberID: origin,
                    incidentSequence: seq,
                    updatedAtMs: member.emergency?.updatedAtMs.map(RoomUInt64Decimal.encode) ?? localObsText,
                    stale: false,
                    lastKnownState: state
                )
            } else if remoteEvidenceStale {
                let lastKnown: String?
                if let explicitLast = member.emergency?.lastKnownState, explicitLast != .unknown {
                    lastKnown = explicitLast.rawValue
                } else if let current = member.emergency?.state, current != .unknown {
                    lastKnown = current.rawValue
                } else {
                    lastKnown = nil
                }
                // 房主失联/状态过期后，绝不能把远端写成 "notLatched" 或 "已解除"，只能降级为 unknown + staleReport。
                emergency = RoomViewEmergency(
                    state: "unknown",
                    evidence: "staleReport",
                    originMemberID: member.emergency?.originMemberID,
                    incidentSequence: member.emergency?.incidentSequence.map(RoomUInt64Decimal.encode),
                    updatedAtMs: member.emergency?.updatedAtMs.map(RoomUInt64Decimal.encode) ?? roomUpdatedText,
                    stale: true,
                    lastKnownState: lastKnown
                )
            } else if let reported = member.emergency {
                let evidence = reported.state == .unknown ? "unavailable" : "hostReport"
                let lastKnown: String? = reported.state != .unknown
                    ? reported.state.rawValue
                    : (reported.lastKnownState.flatMap { $0 == .unknown ? nil : $0.rawValue })
                emergency = RoomViewEmergency(
                    state: reported.state.rawValue,
                    evidence: evidence,
                    originMemberID: reported.originMemberID,
                    incidentSequence: reported.incidentSequence.map(RoomUInt64Decimal.encode),
                    updatedAtMs: reported.updatedAtMs.map(RoomUInt64Decimal.encode) ?? roomUpdatedText,
                    stale: false,
                    lastKnownState: lastKnown
                )
            } else {
                emergency = RoomViewEmergency(
                    state: "unknown",
                    evidence: "unavailable",
                    originMemberID: nil,
                    incidentSequence: nil,
                    updatedAtMs: nil,
                    stale: false,
                    lastKnownState: nil
                )
            }

            // Ready 是房主确认的状态。成员端的房主证据失效后，旧 Ready 不再是当前事实：
            // 与在线 / 机器人 / 急停证据一样降级，任何成员（含本机）都不输出 Ready（#611）。房主端的权威在本机，不受影响。
            let ready = hostStale ? false : member.ready

            return RoomViewMember(
                memberID: member.memberID,
                device: device,
                isHost: isHost,
                station: member.station.map { Int($0.rawValue) },
                ready: ready,
                presence: presence,
                roomLinks: roomLinks,
                robot: robot,
                emergency: emergency
            )
        }

        return RoomStateView(
            schemaVersion: RoomStateView.currentSchemaVersion,
            roomID: RoomUInt64Decimal.encode(input.roomID),
            // 空串表示调用方没有房间码来源：输出 null，不把空串当成房间码。
            roomCode: input.roomCode.isEmpty ? nil : input.roomCode,
            protocolVersion: "msrm-v2",
            localMemberID: input.localMemberID,
            revision: RoomUInt64Decimal.encode(input.revision),
            source: "v2Authority",
            updatedAtMs: roomUpdatedText,
            stale: hostStale,
            members: members
        )
    }
}
