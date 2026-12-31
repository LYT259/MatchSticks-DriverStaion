import Foundation
import DSCore

// MARK: - ADR-0031 P7：生产只读证据采集器与磁盘导出器（format v1）
//
// 本文件实现 docs/protocol/room-p7-evidence.md 第 9 节与 scripts/room-p7/ 对齐的生产只读证据落盘层：
// - 严格只读观察者：只 import Foundation 与 DSCore，零 UI、零套接字、零后台线程、零机器人控制或安全门调用；
// - 三平台一致（macOS / Linux / Windows Swift 6）：内置纯 Swift FIPS 180-4 SHA-256、纯 Swift 规范化 JSON
//   序列化与无区域设置依赖的 UTC ISO-8601 格式化，绝不依赖 CryptoKit / CommonCrypto / 平台日期格式化器差异；
// - 线程安全、有界内存、调用方非阻塞：record(...) 仅在短临界区内完成 O(1) 内存追加，不执行磁盘 I/O 或哈希；
//   export(...) 仅持锁拷贝内存快照，立即放锁后再完成 JSON 编码、SHA-256 计算与原子落盘；
// - 故障关闭（fail-closed）：拒绝 NaN/Infinity/负值/越界时间戳与采样值、拒绝 instance <= 0、拒绝隐私红线命中
//   （IP/MAC/UUID/32 位十六进制凭证/个人路径/邮箱）；单调时钟倒退自动累加 clockAnomalies 并写入 clockAnomaly；
//   超过 maxEvents 上限时停止追加并显式置 truncated = true，绝不无界增长或静默丢弃；
// - 导出格式与 scripts/room-p7/room_p7.py（validate / import / verify / analyze）逐字段一致：
//   device.json、events.jsonl、integrity.json。

// MARK: - 格式常量

public enum RoomP7Format {
    public static let deviceFormat = "room-p7-device"
    public static let integrityFormat = "room-p7-integrity"
    public static let version = 1
    public static let defaultClockDomain = "DispatchTime.uptimeNanoseconds"
    public static let defaultMaxEvents = 250_000
    public static let maxStringLength = 256
    public static let maxIntegerValue: UInt64 = UInt64(Int64.max)
}

// MARK: - 纯 Swift FIPS 180-4 SHA-256（跨平台零外部依赖）

public struct RoomP7SHA256: Sendable {
    private static let initialState: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]

    private static let roundConstants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    private var h0: UInt32 = initialState[0]
    private var h1: UInt32 = initialState[1]
    private var h2: UInt32 = initialState[2]
    private var h3: UInt32 = initialState[3]
    private var h4: UInt32 = initialState[4]
    private var h5: UInt32 = initialState[5]
    private var h6: UInt32 = initialState[6]
    private var h7: UInt32 = initialState[7]

    private var block: [UInt8] = [UInt8](repeating: 0, count: 64)
    private var blockLength: Int = 0
    private var totalBytes: UInt64 = 0

    public init() {}

    public mutating func update(_ data: Data) {
        data.withUnsafeBytes { raw in
            update(raw)
        }
    }

    public mutating func update(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { raw in
            update(raw)
        }
    }

    private mutating func update(_ raw: UnsafeRawBufferPointer) {
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
        let count = raw.count
        guard count > 0 else { return }
        totalBytes &+= UInt64(count)
        var offset = 0

        if blockLength > 0 {
            let needed = 64 - blockLength
            let toCopy = min(needed, count)
            for i in 0..<toCopy {
                block[blockLength + i] = base[offset + i]
            }
            blockLength += toCopy
            offset += toCopy
            if blockLength == 64 {
                compressBlock(block, offset: 0)
                blockLength = 0
            }
        }

        while offset + 64 <= count {
            compressPointer(base + offset)
            offset += 64
        }

        while offset < count {
            block[blockLength] = base[offset]
            blockLength += 1
            offset += 1
        }
    }

    public mutating func finalize() -> [UInt8] {
        let bitLength = totalBytes &* 8
        block[blockLength] = 0x80
        blockLength += 1

        if blockLength > 56 {
            while blockLength < 64 {
                block[blockLength] = 0
                blockLength += 1
            }
            compressBlock(block, offset: 0)
            blockLength = 0
        }

        while blockLength < 56 {
            block[blockLength] = 0
            blockLength += 1
        }

        for shift in stride(from: 56, through: 0, by: -8) {
            block[blockLength] = UInt8(truncatingIfNeeded: bitLength >> UInt64(shift))
            blockLength += 1
        }
        compressBlock(block, offset: 0)
        blockLength = 0

        var digest = [UInt8](repeating: 0, count: 32)
        let words = [h0, h1, h2, h3, h4, h5, h6, h7]
        for (i, w) in words.enumerated() {
            let base = i * 4
            digest[base] = UInt8(truncatingIfNeeded: w >> 24)
            digest[base + 1] = UInt8(truncatingIfNeeded: w >> 16)
            digest[base + 2] = UInt8(truncatingIfNeeded: w >> 8)
            digest[base + 3] = UInt8(truncatingIfNeeded: w)
        }
        return digest
    }

    public mutating func finalizeHex() -> String {
        Self.hexString(finalize())
    }

    public static func hash(_ data: Data) -> [UInt8] {
        var hasher = RoomP7SHA256()
        hasher.update(data)
        return hasher.finalize()
    }

    public static func hexDigest(_ data: Data) -> String {
        hexString(hash(data))
    }

    public static func hexDigest(_ text: String) -> String {
        hexDigest(Data(text.utf8))
    }

    private static func hexString(_ bytes: [UInt8]) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    @inline(__always)
    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }

    private mutating func compressBlock(_ bytes: [UInt8], offset: Int) {
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            compressPointer(base + offset)
        }
    }

    private mutating func compressPointer(_ ptr: UnsafePointer<UInt8>) {
        var w = [UInt32](repeating: 0, count: 64)
        for i in 0..<16 {
            let b = i * 4
            w[i] = (UInt32(ptr[b]) << 24)
                | (UInt32(ptr[b + 1]) << 16)
                | (UInt32(ptr[b + 2]) << 8)
                | UInt32(ptr[b + 3])
        }
        for i in 16..<64 {
            let s0 = Self.rotr(w[i - 15], 7) ^ Self.rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = Self.rotr(w[i - 2], 17) ^ Self.rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }

        var a = h0
        var b = h1
        var c = h2
        var d = h3
        var e = h4
        var f = h5
        var g = h6
        var h = h7

        let k = Self.roundConstants
        for i in 0..<64 {
            let s1 = Self.rotr(e, 6) ^ Self.rotr(e, 11) ^ Self.rotr(e, 25)
            let ch = (e & f) ^ ((~e) & g)
            let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
            let s0 = Self.rotr(a, 2) ^ Self.rotr(a, 13) ^ Self.rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = s0 &+ maj

            h = g
            g = f
            f = e
            e = d &+ temp1
            d = c
            c = b
            b = a
            a = temp1 &+ temp2
        }

        h0 &+= a
        h1 &+= b
        h2 &+= c
        h3 &+= d
        h4 &+= e
        h5 &+= f
        h6 &+= g
        h7 &+= h
    }
}

// MARK: - 隐私与格式校验（对齐 scripts/room-p7/room_p7_lib/model.py）

private enum RoomP7PrivacyGuard {
    struct Rule {
        let label: String
        let regex: NSRegularExpression
        let isIPv4: Bool
    }

    private static let labelRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9_-]{0,15}$")
    private static let runIDRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
    private static let sha40Regex = try! NSRegularExpression(pattern: "^[0-9a-f]{40}$")

    private static let valueRules: [Rule] = [
        Rule(label: "IPv4", regex: try! NSRegularExpression(pattern: "(?<![\\w.])(?:\\d{1,3}\\.){3}\\d{1,3}(?![\\w.])"), isIPv4: true),
        Rule(label: "IPv6", regex: try! NSRegularExpression(pattern: "::[0-9a-f]{1,4}|[0-9a-f]{1,4}::|(?<![0-9a-f:])(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}(?![0-9a-f:])", options: [.caseInsensitive]), isIPv4: false),
        Rule(label: "MAC", regex: try! NSRegularExpression(pattern: "(?<![0-9a-f])(?:[0-9a-f]{2}:){5}[0-9a-f]{2}(?![0-9a-f])", options: [.caseInsensitive]), isIPv4: false),
        Rule(label: "UUID", regex: try! NSRegularExpression(pattern: "(?<![0-9a-f-])[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?![0-9a-f-])", options: [.caseInsensitive]), isIPv4: false),
        Rule(label: "128-bit hex", regex: try! NSRegularExpression(pattern: "(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])", options: [.caseInsensitive]), isIPv4: false),
        Rule(label: "personal path", regex: try! NSRegularExpression(pattern: "/" + "Users/|/" + "home/[A-Za-z0-9_]|[A-Za-z]:\\\\Users\\\\"), isIPv4: false),
        Rule(label: "email", regex: try! NSRegularExpression(pattern: "[\\w.+-]+@[\\w.-]+\\.[A-Za-z]{2,}"), isIPv4: false),
    ]

    static func matchesFull(_ regex: NSRegularExpression, _ value: String) -> Bool {
        let range = NSRange(value.startIndex..., in: value)
        return regex.firstMatch(in: value, options: [], range: range)?.range == range
    }

    static func isValidLabel(_ value: String) -> Bool {
        !value.isEmpty && matchesFull(labelRegex, value) && firstPrivacyViolation(in: value) == nil
    }

    static func isValidTestRunID(_ value: String) -> Bool {
        !value.isEmpty && matchesFull(runIDRegex, value) && firstPrivacyViolation(in: value) == nil
    }

    static func isValidCommitSHA(_ value: String) -> Bool {
        matchesFull(sha40Regex, value)
    }

    static func firstPrivacyViolation(in value: String, exemptIPv4: Bool = false) -> String? {
        let range = NSRange(value.startIndex..., in: value)
        for rule in valueRules {
            if exemptIPv4 && rule.isIPv4 { continue }
            if rule.regex.firstMatch(in: value, options: [], range: range) != nil {
                return rule.label
            }
        }
        return nil
    }
}

// MARK: - 纯 Swift 规范化 JSON 与 UTC ISO-8601

private enum RoomP7JSONValue: Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([RoomP7JSONValue])
    case object([String: RoomP7JSONValue])

    func encodeCanonical() throws -> String {
        var out = String()
        try append(to: &out)
        return out
    }

    private func append(to out: inout String) throws {
        switch self {
        case .null:
            out.append("null")
        case .bool(let v):
            out.append(v ? "true" : "false")
        case .int(let v):
            out.append(String(v))
        case .double(let v):
            guard v.isFinite else {
                throw RoomP7ExportError.invalidConfiguration("non-finite floating-point value")
            }
            let normalized = v == 0 ? 0.0 : v
            out.append(String(normalized))
        case .string(let s):
            Self.appendEscapedString(s, to: &out)
        case .array(let items):
            out.append("[")
            for (index, item) in items.enumerated() {
                if index > 0 { out.append(",") }
                try item.append(to: &out)
            }
            out.append("]")
        case .object(let dict):
            out.append("{")
            let sortedKeys = dict.keys.sorted()
            for (index, key) in sortedKeys.enumerated() {
                if index > 0 { out.append(",") }
                Self.appendEscapedString(key, to: &out)
                out.append(":")
                if let val = dict[key] {
                    try val.append(to: &out)
                } else {
                    out.append("null")
                }
            }
            out.append("}")
        }
    }

    private static func appendEscapedString(_ value: String, to out: inout String) {
        out.append("\"")
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x00..<0x20:
                let hex = String(scalar.value, radix: 16, uppercase: false)
                out.append("\\u")
                if hex.count < 4 {
                    out.append(String(repeating: "0", count: 4 - hex.count))
                }
                out.append(hex)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out.append("\"")
    }
}

public enum RoomP7ISO8601UTC {
    public static func format(_ date: Date) -> String {
        let rawSeconds = date.timeIntervalSince1970
        let wholeSeconds: Int64
        if rawSeconds.isFinite {
            let floored = floor(rawSeconds)
            if floored >= Double(Int64.min / 2) && floored <= Double(Int64.max / 2) {
                wholeSeconds = Int64(floored)
            } else {
                wholeSeconds = 0
            }
        } else {
            wholeSeconds = 0
        }
        return formatUnixSeconds(wholeSeconds)
    }

    public static func formatUnixSeconds(_ unixSeconds: Int64) -> String {
        let secsPerDay: Int64 = 86_400
        var days = unixSeconds / secsPerDay
        var rem = unixSeconds % secsPerDay
        if rem < 0 {
            rem += secsPerDay
            days -= 1
        }
        let hour = rem / 3600
        let minute = (rem % 3600) / 60
        let second = rem % 60

        // Howard Hinnant civil_from_days（纯整数历法换算，三平台无 locale/timezone 差异）
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        let year = y + (month <= 2 ? 1 : 0)

        return "\(pad(year, width: 4))-\(pad(month, width: 2))-\(pad(day, width: 2))T\(pad(hour, width: 2)):\(pad(minute, width: 2)):\(pad(second, width: 2))Z"
    }

    private static func pad(_ value: Int64, width: Int) -> String {
        let s = String(value)
        if s.count >= width { return s }
        return String(repeating: "0", count: width - s.count) + s
    }
}

// MARK: - 设备身份元数据（device.json）

public struct RoomP7AppBuildInfo: Equatable, Sendable {
    public var version: String
    public var commitSHA: String

    public init(version: String, commitSHA: String) {
        self.version = version
        self.commitSHA = commitSHA
    }
}

public struct RoomP7PlatformInfo: Equatable, Sendable {
    public enum Family: String, Codable, Sendable, CaseIterable {
        case macOS = "macOS"
        case windows = "Windows"
        case linux = "Linux"
    }

    public var family: Family
    public var version: String
    public var distribution: String?

    public init(family: Family, version: String, distribution: String? = nil) {
        self.family = family
        self.version = version
        self.distribution = distribution
    }

    /// 由本机实际系统探测（RoomLocalOSDetector）映射为 P7 规范格式（macOS / Windows / Linux）。
    public static func current() -> RoomP7PlatformInfo {
        let detected = RoomLocalOSDetector.current()
        let family: Family
        switch detected.family.lowercased() {
        case "macos": family = .macOS
        case "windows": family = .windows
        case "linux": family = .linux
        default:
            #if os(macOS)
            family = .macOS
            #elseif os(Windows)
            family = .windows
            #else
            family = .linux
            #endif
        }
        return RoomP7PlatformInfo(
            family: family,
            version: detected.version ?? "",
            distribution: detected.distribution
        )
    }
}

public struct RoomP7Interfaces: Equatable, Sendable {
    public var ethernet: Bool
    public var wifi: Bool
    public var bluetooth: Bool

    public init(ethernet: Bool, wifi: Bool, bluetooth: Bool) {
        self.ethernet = ethernet
        self.wifi = wifi
        self.bluetooth = bluetooth
    }
}

public struct RoomP7ClockInfo: Equatable, Sendable {
    public var domain: String
    public var probeDomain: String?
    public var pausesDuringSleep: Bool

    public init(
        domain: String = RoomP7Format.defaultClockDomain,
        probeDomain: String? = RoomP7Format.defaultClockDomain,
        pausesDuringSleep: Bool = true
    ) {
        self.domain = domain
        self.probeDomain = probeDomain
        self.pausesDuringSleep = pausesDuringSleep
    }
}

public enum RoomP7DeviceKind: String, Codable, Sendable, CaseIterable {
    case ds = "ds"
    case robotObserver = "robotObserver"
}

public enum RoomP7DeviceRole: String, Codable, Sendable, CaseIterable {
    case host = "host"
    case member = "member"
}

public enum RoomP7BluetoothRole: String, Codable, Sendable, CaseIterable {
    case peripheral = "peripheral"
    case central = "central"
    case none = "none"
}

public struct RoomP7DeviceMetadata: Equatable, Sendable {
    public var testRunID: String
    /// 匿名设备编号（如 D1–D6），绝非主机名或随机 UUID deviceID。
    public var label: String
    public var kind: RoomP7DeviceKind
    public var role: RoomP7DeviceRole
    public var memberID: Int
    public var platform: RoomP7PlatformInfo
    public var app: RoomP7AppBuildInfo
    public var bluetoothRole: RoomP7BluetoothRole
    public var interfaces: RoomP7Interfaces
    public var clock: RoomP7ClockInfo
    public var synthetic: Bool
    /// 仅 robotObserver 可选填：被观察的匿名设备编号（如 D1）。
    public var observes: String?
    /// 显式指定的 ISO-8601 UTC 采集时间；nil 时在导出时刻取 UTC 当前时间。
    public var capturedAt: String?

    public init(
        testRunID: String,
        label: String,
        kind: RoomP7DeviceKind = .ds,
        role: RoomP7DeviceRole,
        memberID: Int,
        platform: RoomP7PlatformInfo,
        app: RoomP7AppBuildInfo,
        bluetoothRole: RoomP7BluetoothRole,
        interfaces: RoomP7Interfaces,
        clock: RoomP7ClockInfo = RoomP7ClockInfo(),
        synthetic: Bool = false,
        observes: String? = nil,
        capturedAt: String? = nil
    ) {
        self.testRunID = testRunID
        self.label = label
        self.kind = kind
        self.role = role
        self.memberID = memberID
        self.platform = platform
        self.app = app
        self.bluetoothRole = bluetoothRole
        self.interfaces = interfaces
        self.clock = clock
        self.synthetic = synthetic
        self.observes = observes
        self.capturedAt = capturedAt
    }

    public func validate() throws {
        guard RoomP7PrivacyGuard.isValidTestRunID(testRunID) else {
            throw RoomP7ExportError.invalidConfiguration("invalid testRunID")
        }
        guard RoomP7PrivacyGuard.isValidLabel(label) else {
            throw RoomP7ExportError.invalidConfiguration("invalid anonymous device label")
        }
        if let observes {
            guard RoomP7PrivacyGuard.isValidLabel(observes) else {
                throw RoomP7ExportError.invalidConfiguration("invalid observes label")
            }
        }
        if let capturedAt {
            guard !capturedAt.isEmpty, capturedAt.count <= RoomP7Format.maxStringLength,
                  RoomP7PrivacyGuard.firstPrivacyViolation(in: capturedAt) == nil else {
                throw RoomP7ExportError.invalidConfiguration("invalid capturedAt timestamp")
            }
        }
        guard memberID >= 0 else {
            throw RoomP7ExportError.invalidConfiguration("memberID must be non-negative")
        }
        guard !app.version.isEmpty, app.version.count <= RoomP7Format.maxStringLength,
              RoomP7PrivacyGuard.firstPrivacyViolation(in: app.version) == nil else {
            throw RoomP7ExportError.invalidConfiguration("invalid app.version")
        }
        guard RoomP7PrivacyGuard.isValidCommitSHA(app.commitSHA) else {
            throw RoomP7ExportError.invalidConfiguration("app.commitSHA must be a 40-character lowercase hex SHA")
        }
        guard platform.version.count <= RoomP7Format.maxStringLength,
              RoomP7PrivacyGuard.firstPrivacyViolation(in: platform.version, exemptIPv4: true) == nil else {
            throw RoomP7ExportError.invalidConfiguration("invalid platform.version")
        }
        if let dist = platform.distribution {
            guard !dist.isEmpty, dist.count <= RoomP7Format.maxStringLength,
                  RoomP7PrivacyGuard.firstPrivacyViolation(in: dist) == nil else {
                throw RoomP7ExportError.invalidConfiguration("invalid platform.distribution")
            }
        }
        if !interfaces.bluetooth && bluetoothRole != .none {
            throw RoomP7ExportError.invalidConfiguration("bluetoothRole must be none when bluetooth interface is unavailable")
        }
        guard !clock.domain.isEmpty, clock.domain.count <= RoomP7Format.maxStringLength,
              RoomP7PrivacyGuard.firstPrivacyViolation(in: clock.domain) == nil else {
            throw RoomP7ExportError.invalidConfiguration("invalid clock.domain")
        }
        if let probeDomain = clock.probeDomain {
            guard !probeDomain.isEmpty, probeDomain.count <= RoomP7Format.maxStringLength,
                  RoomP7PrivacyGuard.firstPrivacyViolation(in: probeDomain) == nil else {
                throw RoomP7ExportError.invalidConfiguration("invalid clock.probeDomain")
            }
        }
    }

    fileprivate func toJSONValue(defaultCapturedAt: String) -> RoomP7JSONValue {
        var clockObj: [String: RoomP7JSONValue] = [
            "domain": .string(clock.domain),
            "pausesDuringSleep": .bool(clock.pausesDuringSleep),
        ]
        if let probeDomain = clock.probeDomain {
            clockObj["probeDomain"] = .string(probeDomain)
        }
        let platformObj: [String: RoomP7JSONValue] = [
            "distribution": platform.distribution.map { .string($0) } ?? .null,
            "family": .string(platform.family.rawValue),
            "version": .string(platform.version),
        ]
        var obj: [String: RoomP7JSONValue] = [
            "app": .object([
                "commitSHA": .string(app.commitSHA),
                "version": .string(app.version),
            ]),
            "bluetoothRole": .string(bluetoothRole.rawValue),
            "capturedAt": .string(capturedAt ?? defaultCapturedAt),
            "clock": .object(clockObj),
            "format": .string(RoomP7Format.deviceFormat),
            "interfaces": .object([
                "bluetooth": .bool(interfaces.bluetooth),
                "ethernet": .bool(interfaces.ethernet),
                "wifi": .bool(interfaces.wifi),
            ]),
            "kind": .string(kind.rawValue),
            "label": .string(label),
            "memberID": .int(Int64(memberID)),
            "platform": .object(platformObj),
            "role": .string(role.rawValue),
            "synthetic": .bool(synthetic),
            "testRunID": .string(testRunID),
            "version": .int(Int64(RoomP7Format.version)),
        ]
        if let observes {
            obj["observes"] = .string(observes)
        }
        return .object(obj)
    }
}

// MARK: - 事件模型（完整覆盖 scripts/room-p7/room_p7_lib/model.py EVENT_SPECS 24 类事件）

public enum RoomP7LinkKind: String, Codable, Sendable, CaseIterable {
    case ethernet = "ethernet"
    case wifi = "wifi"
    case bluetooth = "bluetooth"

    public init(multilinkKind: MatchRoomMultilinkPath.Kind) {
        switch multilinkKind {
        case .ethernet: self = .ethernet
        case .wifi: self = .wifi
        case .bluetooth: self = .bluetooth
        }
    }
}

public enum RoomP7LinkState: String, Codable, Sendable, CaseIterable {
    case connecting = "connecting"
    case available = "available"
    case down = "down"
    case protocolConflict = "protocolConflict"

    public init(multilinkState: MatchRoomMultilinkPath.State) {
        switch multilinkState {
        case .connecting: self = .connecting
        case .available: self = .available
        case .down: self = .down
        case .protocolConflict: self = .protocolConflict
        }
    }
}

public enum RoomP7ScenarioState: String, Codable, Sendable, CaseIterable {
    case begin = "begin"
    case end = "end"
}

public enum RoomP7Direction: String, Codable, Sendable, CaseIterable {
    case rx = "rx"
    case tx = "tx"
}

public enum RoomP7RoomState: String, Codable, Sendable, CaseIterable {
    case outside = "outside"
    case joining = "joining"
    case inRoom = "inRoom"
    case reconnecting = "reconnecting"
}

public enum RoomP7EventRole: String, Codable, Sendable, CaseIterable {
    case host = "host"
    case member = "member"
    case none = "none"
}

public enum RoomP7ReadySource: String, Codable, Sendable, CaseIterable {
    case host = "host"
    case local = "local"
}

public enum RoomP7Phase: String, Codable, Sendable, CaseIterable {
    case lobby = "lobby"
    case countdown = "countdown"
    case auto = "auto"
    case transition = "transition"
    case teleop = "teleop"
    case finished = "finished"

    public init(matchRoomPhase: MatchRoomPhase) {
        switch matchRoomPhase {
        case .auto: self = .auto
        case .transition: self = .transition
        case .teleop: self = .teleop
        }
    }
}

public enum RoomP7MatchState: String, Codable, Sendable, CaseIterable {
    case idle = "idle"
    case armed = "armed"
    case running = "running"
    case finished = "finished"
    case aborted = "aborted"
}

public enum RoomP7StopKey: String, Codable, Sendable, CaseIterable {
    case space = "space"
    case `return` = "return"
    case backspace = "backspace"
}

public enum RoomP7KeyScope: String, Codable, Sendable, CaseIterable {
    case foreground = "foreground"
    case global = "global"
}

public enum RoomP7LatchSource: String, Codable, Sendable, CaseIterable {
    case localKey = "localKey"
    case remoteEvent = "remoteEvent"
    case manualReset = "manualReset"
    case network = "network"
    case other = "other"
}

public enum RoomP7SafetyOutput: String, Codable, Sendable, CaseIterable {
    case disable = "disable"
    case estop = "estop"
    case enable = "enable"
    case none = "none"
}

public enum RoomP7PresenceState: String, Codable, Sendable, CaseIterable {
    case online = "online"
    case offline = "offline"
    case unknown = "unknown"
}

public enum RoomP7DiscoveryState: String, Codable, Sendable, CaseIterable {
    case start = "start"
    case hit = "hit"
    case stop = "stop"
    case fail = "fail"
}

public enum RoomP7BadFrameAction: String, Codable, Sendable, CaseIterable {
    case rejected = "rejected"
    case accepted = "accepted"
}

public enum RoomP7MessageKind: String, Codable, Sendable, CaseIterable {
    case heartbeat = "heartbeat"
    case safetyState = "safetyState"
    case station = "station"
    case ready = "ready"
    case countdown = "countdown"
    case matchStart = "matchStart"
    case phase = "phase"
    case abort = "abort"
    case snapshot = "snapshot"
    case join = "join"
    case rejoin = "rejoin"
    case joinAccept = "joinAccept"
    case rejected = "rejected"
    case log = "log"
    case diagnostic = "diagnostic"
    case emergency = "emergency"
}

public enum RoomP7MessageDirection: Equatable, Sendable {
    case tx(links: [RoomP7LinkKind], target: Int? = nil)
    case rx(link: RoomP7LinkKind?, dup: Bool, late: Bool, conflict: Bool)
}

public struct RoomP7MessageEvent: Equatable, Sendable {
    public var direction: RoomP7MessageDirection
    public var kind: RoomP7MessageKind
    // ADR-0031 普通消息信封键的三个可记录字段（membershipID 按凭证处理，永不入证据）
    public var sender: Int?
    public var attachment: UInt64?
    public var messageID: UInt64?
    // 急停消息事件键
    public var origin: Int?
    public var incidentSeq: UInt64?
    // 心跳 / 权威状态 / 赛程可选字段
    public var revision: UInt64?
    public var fp: UInt64?
    public var matchID: UInt64?
    public var hbSeq: UInt64?
    public var echoSeq: UInt64?
    public var participants: [Int]?
    public var member: Int?
    public var station: Int?
    public var want: Bool?
    public var latched: Bool?
    public var requestMessageID: UInt64?
    public var requestKind: String?

    public init(
        direction: RoomP7MessageDirection,
        kind: RoomP7MessageKind,
        sender: Int? = nil,
        attachment: UInt64? = nil,
        messageID: UInt64? = nil,
        origin: Int? = nil,
        incidentSeq: UInt64? = nil,
        revision: UInt64? = nil,
        fp: UInt64? = nil,
        matchID: UInt64? = nil,
        hbSeq: UInt64? = nil,
        echoSeq: UInt64? = nil,
        participants: [Int]? = nil,
        member: Int? = nil,
        station: Int? = nil,
        want: Bool? = nil,
        latched: Bool? = nil,
        requestMessageID: UInt64? = nil,
        requestKind: String? = nil
    ) {
        self.direction = direction
        self.kind = kind
        self.sender = sender
        self.attachment = attachment
        self.messageID = messageID
        self.origin = origin
        self.incidentSeq = incidentSeq
        self.revision = revision
        self.fp = fp
        self.matchID = matchID
        self.hbSeq = hbSeq
        self.echoSeq = echoSeq
        self.participants = participants
        self.member = member
        self.station = station
        self.want = want
        self.latched = latched
        self.requestMessageID = requestMessageID
        self.requestKind = requestKind
    }

    public static func normalTx(
        kind: RoomP7MessageKind,
        links: [RoomP7LinkKind],
        target: Int?,
        sender: Int,
        attachment: UInt64,
        messageID: UInt64,
        revision: UInt64? = nil,
        fp: UInt64? = nil,
        matchID: UInt64? = nil,
        hbSeq: UInt64? = nil,
        echoSeq: UInt64? = nil,
        participants: [Int]? = nil,
        member: Int? = nil,
        station: Int? = nil,
        want: Bool? = nil,
        latched: Bool? = nil,
        requestMessageID: UInt64? = nil,
        requestKind: String? = nil
    ) -> RoomP7MessageEvent {
        RoomP7MessageEvent(
            direction: .tx(links: links, target: target),
            kind: kind,
            sender: sender,
            attachment: attachment,
            messageID: messageID,
            revision: revision,
            fp: fp,
            matchID: matchID,
            hbSeq: hbSeq,
            echoSeq: echoSeq,
            participants: participants,
            member: member,
            station: station,
            want: want,
            latched: latched,
            requestMessageID: requestMessageID,
            requestKind: requestKind
        )
    }

    public static func normalRx(
        kind: RoomP7MessageKind,
        link: RoomP7LinkKind?,
        dup: Bool,
        late: Bool,
        conflict: Bool,
        sender: Int,
        attachment: UInt64,
        messageID: UInt64,
        revision: UInt64? = nil,
        fp: UInt64? = nil,
        matchID: UInt64? = nil,
        hbSeq: UInt64? = nil,
        echoSeq: UInt64? = nil,
        participants: [Int]? = nil,
        member: Int? = nil,
        station: Int? = nil,
        want: Bool? = nil,
        latched: Bool? = nil,
        requestMessageID: UInt64? = nil,
        requestKind: String? = nil
    ) -> RoomP7MessageEvent {
        RoomP7MessageEvent(
            direction: .rx(link: link, dup: dup, late: late, conflict: conflict),
            kind: kind,
            sender: sender,
            attachment: attachment,
            messageID: messageID,
            revision: revision,
            fp: fp,
            matchID: matchID,
            hbSeq: hbSeq,
            echoSeq: echoSeq,
            participants: participants,
            member: member,
            station: station,
            want: want,
            latched: latched,
            requestMessageID: requestMessageID,
            requestKind: requestKind
        )
    }

    public static func heartbeatTx(
        links: [RoomP7LinkKind],
        target: Int,
        sender: Int,
        attachment: UInt64,
        messageID: UInt64,
        hbSeq: UInt64,
        echoSeq: UInt64,
        revision: UInt64,
        fp: UInt64
    ) -> RoomP7MessageEvent {
        .normalTx(
            kind: .heartbeat,
            links: links,
            target: target,
            sender: sender,
            attachment: attachment,
            messageID: messageID,
            revision: revision,
            fp: fp,
            hbSeq: hbSeq,
            echoSeq: echoSeq
        )
    }

    public static func heartbeatRx(
        link: RoomP7LinkKind?,
        dup: Bool,
        late: Bool,
        conflict: Bool,
        sender: Int,
        attachment: UInt64,
        messageID: UInt64,
        hbSeq: UInt64,
        echoSeq: UInt64,
        revision: UInt64,
        fp: UInt64
    ) -> RoomP7MessageEvent {
        .normalRx(
            kind: .heartbeat,
            link: link,
            dup: dup,
            late: late,
            conflict: conflict,
            sender: sender,
            attachment: attachment,
            messageID: messageID,
            revision: revision,
            fp: fp,
            hbSeq: hbSeq,
            echoSeq: echoSeq
        )
    }

    public static func emergencyTx(
        links: [RoomP7LinkKind],
        target: Int?,
        origin: Int,
        incidentSeq: UInt64,
        sender: Int? = nil,
        attachment: UInt64? = nil,
        messageID: UInt64? = nil
    ) -> RoomP7MessageEvent {
        RoomP7MessageEvent(
            direction: .tx(links: links, target: target),
            kind: .emergency,
            sender: sender,
            attachment: attachment,
            messageID: messageID,
            origin: origin,
            incidentSeq: incidentSeq
        )
    }

    public static func emergencyRx(
        link: RoomP7LinkKind?,
        dup: Bool,
        late: Bool,
        conflict: Bool,
        origin: Int,
        incidentSeq: UInt64
    ) -> RoomP7MessageEvent {
        RoomP7MessageEvent(
            direction: .rx(link: link, dup: dup, late: late, conflict: conflict),
            kind: .emergency,
            origin: origin,
            incidentSeq: incidentSeq
        )
    }
}

public enum RoomP7EventPayload: Equatable, Sendable {
    case scenario(id: String, instance: Int, state: RoomP7ScenarioState)
    case probe(id: UInt64, direction: RoomP7Direction)
    case anchor(ref: String, refTimeNs: UInt64, errNs: UInt64, src: String)
    case clock(domain: String, probeDomain: String? = nil)
    case clockAnomaly(detail: String)
    case iface(kind: RoomP7LinkKind, available: Bool)
    case link(peer: Int, kind: RoomP7LinkKind, inst: Int, state: RoomP7LinkState, reason: String? = nil)
    case room(state: RoomP7RoomState, role: RoomP7EventRole, memberID: Int, attachmentID: UInt64)
    case station(member: Int, station: Int?, revision: UInt64)
    case ready(member: Int, ready: Bool, revision: UInt64, source: RoomP7ReadySource)
    case state(revision: UInt64, fp: UInt64, matchID: UInt64, phase: RoomP7Phase)
    case match(state: RoomP7MatchState, matchID: UInt64, reason: String? = nil)
    case key(key: RoomP7StopKey, scope: RoomP7KeyScope)
    case latch(latched: Bool, source: RoomP7LatchSource, origin: Int?, incidentSeq: UInt64?)
    case safety(output: RoomP7SafetyOutput, reason: String)
    case controlOut(enabled: Bool, mode: Int, estop: Bool, ctlSeq: UInt64? = nil)
    case robotLink(connected: Bool, robotEstop: Bool, watchdogTripped: Bool, txHz: Double, rxHz: Double, lossStreak: Int)
    case robotObs(enabled: Bool, estop: Bool, mode: Int, watchdog: Bool, ctlSeq: UInt64)
    case presence(peer: Int, state: RoomP7PresenceState, evidence: String)
    case discovery(state: RoomP7DiscoveryState, attempt: Int)
    case leakScan(scope: String, frames: Int, hits: Int)
    case badFrame(link: String? = nil, action: RoomP7BadFrameAction, detail: String? = nil)
    case note(text: String)
    case msg(RoomP7MessageEvent)
}

// MARK: - 时间戳、记录结果与错误类型

public enum RoomP7Timestamp: Equatable, Sendable {
    case nanoseconds(UInt64)
    case milliseconds(Double)
    case seconds(TimeInterval)

    /// 故障关闭换算为 [0, Int64.max] 纳秒整数；拒绝 NaN、±Infinity、负值与溢出。
    public func validatedNanoseconds() -> Int64? {
        switch self {
        case .nanoseconds(let ns):
            guard ns <= RoomP7Format.maxIntegerValue else { return nil }
            return Int64(ns)
        case .milliseconds(let ms):
            guard ms.isFinite, ms >= 0, ms <= 9_223_372_036_854.0 else { return nil }
            let scaled = (ms * 1_000_000.0).rounded()
            guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else { return nil }
            return Int64(scaled)
        case .seconds(let sec):
            guard sec.isFinite, sec >= 0, sec <= 9_223_372_036.0 else { return nil }
            let scaled = (sec * 1_000_000_000.0).rounded()
            guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else { return nil }
            return Int64(scaled)
        }
    }
}

public enum RoomP7RejectionReason: Equatable, Sendable {
    case invalidTimestamp
    case invalidWallClock
    case invalidScenarioInstance(Int)
    case invalidIntegerField(String)
    case invalidNumericField(String)
    case invalidStringField(String)
    case missingRequiredMessageField(String)
    case privacyViolation(field: String, pattern: String)
}

public enum RoomP7RecordOutcome: Equatable, Sendable {
    case recorded(seq: Int64, timestampNs: Int64)
    case recordedWithClockAnomaly(seq: Int64, clampedTimestampNs: Int64, regressionNs: Int64)
    case truncated(droppedTotal: Int)
    case rejected(RoomP7RejectionReason)

    public var isAccepted: Bool {
        switch self {
        case .recorded, .recordedWithClockAnomaly: return true
        case .truncated, .rejected: return false
        }
    }
}

public enum RoomP7ExportError: Error, Equatable, Sendable {
    case invalidConfiguration(String)
    case destinationAlreadyExists(String)
    case symlinkRefused(String)
    case ioFailed(String)
}

public struct RoomP7RecorderStats: Equatable, Sendable {
    public var eventCount: Int
    public var maxEvents: Int
    public var firstSeq: Int64?
    public var lastSeq: Int64?
    public var truncated: Bool
    public var droppedEventCount: Int
    public var clockAnomalies: Int
    public var rejectedEventCount: Int

    public var clockAnomaly: Bool { clockAnomalies > 0 }
}

public struct RoomP7RenderedBundle: Equatable, Sendable {
    public var deviceJSON: Data
    public var eventsJSONL: Data
    public var integrityJSON: Data
    public var deviceSHA256: String
    public var eventsSHA256: String
    public var lineCount: Int
    public var firstSeq: Int64?
    public var lastSeq: Int64?
    public var truncated: Bool
    public var clockAnomalies: Int
    public var droppedEventCount: Int
    public var writtenAt: String

    public var clockAnomaly: Bool { clockAnomalies > 0 }
}

public struct RoomP7ExportResult: Equatable, Sendable {
    public var directoryURL: URL
    public var deviceFileURL: URL
    public var eventsFileURL: URL
    public var integrityFileURL: URL
    public var deviceBytes: Int
    public var eventsBytes: Int
    public var integrityBytes: Int
    public var deviceSHA256: String
    public var eventsSHA256: String
    public var lineCount: Int
    public var firstSeq: Int64?
    public var lastSeq: Int64?
    public var truncated: Bool
    public var clockAnomalies: Int
    public var droppedEventCount: Int
    public var writtenAt: String

    public var clockAnomaly: Bool { clockAnomalies > 0 }
}

public struct RoomP7VerificationResult: Equatable, Sendable {
    public var isValid: Bool
    public var problems: [String]
}

// MARK: - 内部记录条目与校验

private struct RoomP7RecordedEvent: Sendable {
    let seq: Int64
    let t: Int64
    let tWallMs: Int64?
    let payload: RoomP7EventPayload

    func toJSONValue() -> RoomP7JSONValue {
        var obj: [String: RoomP7JSONValue] = [
            "seq": .int(seq),
            "t": .int(t),
        ]
        if let tWallMs {
            obj["tWallMs"] = .int(tWallMs)
        }
        switch payload {
        case .scenario(let id, let instance, let state):
            obj["type"] = .string("scenario")
            obj["id"] = .string(id)
            obj["instance"] = .int(Int64(instance))
            obj["state"] = .string(state.rawValue)
        case .probe(let id, let direction):
            obj["type"] = .string("probe")
            obj["id"] = .int(Int64(id))
            obj["dir"] = .string(direction.rawValue)
        case .anchor(let ref, let refTimeNs, let errNs, let src):
            obj["type"] = .string("anchor")
            obj["ref"] = .string(ref)
            obj["refTimeNs"] = .int(Int64(refTimeNs))
            obj["errNs"] = .int(Int64(errNs))
            obj["src"] = .string(src)
        case .clock(let domain, let probeDomain):
            obj["type"] = .string("clock")
            obj["domain"] = .string(domain)
            if let probeDomain { obj["probeDomain"] = .string(probeDomain) }
        case .clockAnomaly(let detail):
            obj["type"] = .string("clockAnomaly")
            obj["detail"] = .string(detail)
        case .iface(let kind, let available):
            obj["type"] = .string("iface")
            obj["kind"] = .string(kind.rawValue)
            obj["available"] = .bool(available)
        case .link(let peer, let kind, let inst, let state, let reason):
            obj["type"] = .string("link")
            obj["peer"] = .int(Int64(peer))
            obj["kind"] = .string(kind.rawValue)
            obj["inst"] = .int(Int64(inst))
            obj["state"] = .string(state.rawValue)
            if let reason { obj["reason"] = .string(reason) }
        case .room(let state, let role, let memberID, let attachmentID):
            obj["type"] = .string("room")
            obj["state"] = .string(state.rawValue)
            obj["role"] = .string(role.rawValue)
            obj["memberID"] = .int(Int64(memberID))
            obj["attachmentID"] = .int(Int64(attachmentID))
        case .station(let member, let station, let revision):
            obj["type"] = .string("station")
            obj["member"] = .int(Int64(member))
            obj["station"] = station.map { .int(Int64($0)) } ?? .null
            obj["revision"] = .int(Int64(revision))
        case .ready(let member, let ready, let revision, let source):
            obj["type"] = .string("ready")
            obj["member"] = .int(Int64(member))
            obj["ready"] = .bool(ready)
            obj["revision"] = .int(Int64(revision))
            obj["source"] = .string(source.rawValue)
        case .state(let revision, let fp, let matchID, let phase):
            obj["type"] = .string("state")
            obj["revision"] = .int(Int64(revision))
            obj["fp"] = .int(Int64(fp))
            obj["matchID"] = .int(Int64(matchID))
            obj["phase"] = .string(phase.rawValue)
        case .match(let state, let matchID, let reason):
            obj["type"] = .string("match")
            obj["state"] = .string(state.rawValue)
            obj["matchID"] = .int(Int64(matchID))
            if let reason { obj["reason"] = .string(reason) }
        case .key(let key, let scope):
            obj["type"] = .string("key")
            obj["key"] = .string(key.rawValue)
            obj["scope"] = .string(scope.rawValue)
        case .latch(let latched, let source, let origin, let incidentSeq):
            obj["type"] = .string("latch")
            obj["latched"] = .bool(latched)
            obj["source"] = .string(source.rawValue)
            obj["origin"] = origin.map { .int(Int64($0)) } ?? .null
            obj["incidentSeq"] = incidentSeq.map { .int(Int64($0)) } ?? .null
        case .safety(let output, let reason):
            obj["type"] = .string("safety")
            obj["output"] = .string(output.rawValue)
            obj["reason"] = .string(reason)
        case .controlOut(let enabled, let mode, let estop, let ctlSeq):
            obj["type"] = .string("controlOut")
            obj["enabled"] = .bool(enabled)
            obj["mode"] = .int(Int64(mode))
            obj["estop"] = .bool(estop)
            if let ctlSeq { obj["ctlSeq"] = .int(Int64(ctlSeq)) }
        case .robotLink(let connected, let robotEstop, let watchdogTripped, let txHz, let rxHz, let lossStreak):
            obj["type"] = .string("robotLink")
            obj["connected"] = .bool(connected)
            obj["robotEstop"] = .bool(robotEstop)
            obj["watchdogTripped"] = .bool(watchdogTripped)
            obj["txHz"] = .double(txHz)
            obj["rxHz"] = .double(rxHz)
            obj["lossStreak"] = .int(Int64(lossStreak))
        case .robotObs(let enabled, let estop, let mode, let watchdog, let ctlSeq):
            obj["type"] = .string("robotObs")
            obj["enabled"] = .bool(enabled)
            obj["estop"] = .bool(estop)
            obj["mode"] = .int(Int64(mode))
            obj["watchdog"] = .bool(watchdog)
            obj["ctlSeq"] = .int(Int64(ctlSeq))
        case .presence(let peer, let state, let evidence):
            obj["type"] = .string("presence")
            obj["peer"] = .int(Int64(peer))
            obj["state"] = .string(state.rawValue)
            obj["evidence"] = .string(evidence)
        case .discovery(let state, let attempt):
            obj["type"] = .string("discovery")
            obj["state"] = .string(state.rawValue)
            obj["attempt"] = .int(Int64(attempt))
        case .leakScan(let scope, let frames, let hits):
            obj["type"] = .string("leakScan")
            obj["scope"] = .string(scope)
            obj["frames"] = .int(Int64(frames))
            obj["hits"] = .int(Int64(hits))
        case .badFrame(let link, let action, let detail):
            obj["type"] = .string("badFrame")
            if let link { obj["link"] = .string(link) }
            obj["action"] = .string(action.rawValue)
            if let detail { obj["detail"] = .string(detail) }
        case .note(let text):
            obj["type"] = .string("note")
            obj["text"] = .string(text)
        case .msg(let msg):
            obj["type"] = .string("msg")
            obj["kind"] = .string(msg.kind.rawValue)
            switch msg.direction {
            case .tx(let links, let target):
                obj["dir"] = .string("tx")
                obj["links"] = .array(links.map { .string($0.rawValue) })
                if let target { obj["target"] = .int(Int64(target)) }
            case .rx(let link, let dup, let late, let conflict):
                obj["dir"] = .string("rx")
                if let link { obj["link"] = .string(link.rawValue) }
                obj["dup"] = .bool(dup)
                obj["late"] = .bool(late)
                obj["conflict"] = .bool(conflict)
            }
            if let sender = msg.sender { obj["sender"] = .int(Int64(sender)) }
            if let attachment = msg.attachment { obj["attachment"] = .int(Int64(attachment)) }
            if let messageID = msg.messageID { obj["messageID"] = .int(Int64(messageID)) }
            if let origin = msg.origin { obj["origin"] = .int(Int64(origin)) }
            if let incidentSeq = msg.incidentSeq { obj["incidentSeq"] = .int(Int64(incidentSeq)) }
            if let revision = msg.revision { obj["revision"] = .int(Int64(revision)) }
            if let fp = msg.fp { obj["fp"] = .int(Int64(fp)) }
            if let matchID = msg.matchID { obj["matchID"] = .int(Int64(matchID)) }
            if let hbSeq = msg.hbSeq { obj["hbSeq"] = .int(Int64(hbSeq)) }
            if let echoSeq = msg.echoSeq { obj["echoSeq"] = .int(Int64(echoSeq)) }
            if let participants = msg.participants { obj["participants"] = .array(participants.map { .int(Int64($0)) }) }
            if let member = msg.member { obj["member"] = .int(Int64(member)) }
            if let station = msg.station { obj["station"] = .int(Int64(station)) }
            if let want = msg.want { obj["want"] = .bool(want) }
            if let latched = msg.latched { obj["latched"] = .bool(latched) }
            if let requestMessageID = msg.requestMessageID { obj["requestMessageID"] = .int(Int64(requestMessageID)) }
            if let requestKind = msg.requestKind { obj["requestKind"] = .string(requestKind) }
        }
        return .object(obj)
    }
}

private func validateNonEmptyString(_ value: String, field: String) -> RoomP7RejectionReason? {
    if value.isEmpty || value.count > RoomP7Format.maxStringLength {
        return .invalidStringField(field)
    }
    if let hit = RoomP7PrivacyGuard.firstPrivacyViolation(in: value) {
        return .privacyViolation(field: field, pattern: hit)
    }
    return nil
}

private func validateOptionalString(_ value: String?, field: String) -> RoomP7RejectionReason? {
    guard let value else { return nil }
    return validateNonEmptyString(value, field: field)
}

private func validateNonNegativeInt(_ value: Int, field: String) -> RoomP7RejectionReason? {
    value >= 0 ? nil : .invalidIntegerField(field)
}

private func validateBoundedUInt64(_ value: UInt64, field: String) -> RoomP7RejectionReason? {
    value <= RoomP7Format.maxIntegerValue ? nil : .invalidIntegerField(field)
}

private func validateOptionalBoundedUInt64(_ value: UInt64?, field: String) -> RoomP7RejectionReason? {
    guard let value else { return nil }
    return validateBoundedUInt64(value, field: field)
}

private func validateOptionalNonNegativeInt(_ value: Int?, field: String) -> RoomP7RejectionReason? {
    guard let value else { return nil }
    return validateNonNegativeInt(value, field: field)
}

private func validatePayload(_ payload: RoomP7EventPayload) -> RoomP7RejectionReason? {
    switch payload {
    case .scenario(let id, let instance, _):
        if let err = validateNonEmptyString(id, field: "id") { return err }
        if instance <= 0 { return .invalidScenarioInstance(instance) }
        return nil
    case .probe(let id, _):
        return validateBoundedUInt64(id, field: "id")
    case .anchor(let ref, let refTimeNs, let errNs, let src):
        if let err = validateNonEmptyString(ref, field: "ref") { return err }
        if let err = validateBoundedUInt64(refTimeNs, field: "refTimeNs") { return err }
        if let err = validateBoundedUInt64(errNs, field: "errNs") { return err }
        if let err = validateNonEmptyString(src, field: "src") { return err }
        return nil
    case .clock(let domain, let probeDomain):
        if let err = validateNonEmptyString(domain, field: "domain") { return err }
        return validateOptionalString(probeDomain, field: "probeDomain")
    case .clockAnomaly(let detail):
        return validateNonEmptyString(detail, field: "detail")
    case .iface:
        return nil
    case .link(let peer, _, let inst, _, let reason):
        if let err = validateNonNegativeInt(peer, field: "peer") { return err }
        if let err = validateNonNegativeInt(inst, field: "inst") { return err }
        return validateOptionalString(reason, field: "reason")
    case .room(_, _, let memberID, let attachmentID):
        if let err = validateNonNegativeInt(memberID, field: "memberID") { return err }
        return validateBoundedUInt64(attachmentID, field: "attachmentID")
    case .station(let member, let station, let revision):
        if let err = validateNonNegativeInt(member, field: "member") { return err }
        if let err = validateOptionalNonNegativeInt(station, field: "station") { return err }
        return validateBoundedUInt64(revision, field: "revision")
    case .ready(let member, _, let revision, _):
        if let err = validateNonNegativeInt(member, field: "member") { return err }
        return validateBoundedUInt64(revision, field: "revision")
    case .state(let revision, let fp, let matchID, _):
        if let err = validateBoundedUInt64(revision, field: "revision") { return err }
        if let err = validateBoundedUInt64(fp, field: "fp") { return err }
        return validateBoundedUInt64(matchID, field: "matchID")
    case .match(_, let matchID, let reason):
        if let err = validateBoundedUInt64(matchID, field: "matchID") { return err }
        return validateOptionalString(reason, field: "reason")
    case .key:
        return nil
    case .latch(_, _, let origin, let incidentSeq):
        if let err = validateOptionalNonNegativeInt(origin, field: "origin") { return err }
        return validateOptionalBoundedUInt64(incidentSeq, field: "incidentSeq")
    case .safety(_, let reason):
        return validateNonEmptyString(reason, field: "reason")
    case .controlOut(_, let mode, _, let ctlSeq):
        if let err = validateNonNegativeInt(mode, field: "mode") { return err }
        return validateOptionalBoundedUInt64(ctlSeq, field: "ctlSeq")
    case .robotLink(_, _, _, let txHz, let rxHz, let lossStreak):
        if !txHz.isFinite || txHz < 0 { return .invalidNumericField("txHz") }
        if !rxHz.isFinite || rxHz < 0 { return .invalidNumericField("rxHz") }
        return validateNonNegativeInt(lossStreak, field: "lossStreak")
    case .robotObs(_, _, let mode, _, let ctlSeq):
        if let err = validateNonNegativeInt(mode, field: "mode") { return err }
        return validateBoundedUInt64(ctlSeq, field: "ctlSeq")
    case .presence(let peer, _, let evidence):
        if let err = validateNonNegativeInt(peer, field: "peer") { return err }
        return validateNonEmptyString(evidence, field: "evidence")
    case .discovery(_, let attempt):
        return validateNonNegativeInt(attempt, field: "attempt")
    case .leakScan(let scope, let frames, let hits):
        if let err = validateNonEmptyString(scope, field: "scope") { return err }
        if let err = validateNonNegativeInt(frames, field: "frames") { return err }
        return validateNonNegativeInt(hits, field: "hits")
    case .badFrame(let link, _, let detail):
        if let err = validateOptionalString(link, field: "link") { return err }
        return validateOptionalString(detail, field: "detail")
    case .note(let text):
        return validateNonEmptyString(text, field: "text")
    case .msg(let msg):
        if msg.kind == .emergency {
            guard let origin = msg.origin else { return .missingRequiredMessageField("origin") }
            guard let incidentSeq = msg.incidentSeq else { return .missingRequiredMessageField("incidentSeq") }
            if let err = validateNonNegativeInt(origin, field: "origin") { return err }
            if let err = validateBoundedUInt64(incidentSeq, field: "incidentSeq") { return err }
        } else {
            guard let sender = msg.sender else { return .missingRequiredMessageField("sender") }
            guard let attachment = msg.attachment else { return .missingRequiredMessageField("attachment") }
            guard let messageID = msg.messageID else { return .missingRequiredMessageField("messageID") }
            if let err = validateNonNegativeInt(sender, field: "sender") { return err }
            if let err = validateBoundedUInt64(attachment, field: "attachment") { return err }
            if let err = validateBoundedUInt64(messageID, field: "messageID") { return err }
        }
        if case .tx(_, let target) = msg.direction {
            if let err = validateOptionalNonNegativeInt(target, field: "target") { return err }
        }
        if let err = validateOptionalNonNegativeInt(msg.sender, field: "sender") { return err }
        if let err = validateOptionalBoundedUInt64(msg.attachment, field: "attachment") { return err }
        if let err = validateOptionalBoundedUInt64(msg.messageID, field: "messageID") { return err }
        if let err = validateOptionalNonNegativeInt(msg.origin, field: "origin") { return err }
        if let err = validateOptionalBoundedUInt64(msg.incidentSeq, field: "incidentSeq") { return err }
        if let err = validateOptionalBoundedUInt64(msg.revision, field: "revision") { return err }
        if let err = validateOptionalBoundedUInt64(msg.fp, field: "fp") { return err }
        if let err = validateOptionalBoundedUInt64(msg.matchID, field: "matchID") { return err }
        if let err = validateOptionalBoundedUInt64(msg.hbSeq, field: "hbSeq") { return err }
        if let err = validateOptionalBoundedUInt64(msg.echoSeq, field: "echoSeq") { return err }
        if let err = validateOptionalNonNegativeInt(msg.member, field: "member") { return err }
        if let err = validateOptionalNonNegativeInt(msg.station, field: "station") { return err }
        if let err = validateOptionalBoundedUInt64(msg.requestMessageID, field: "requestMessageID") { return err }
        if let err = validateOptionalString(msg.requestKind, field: "requestKind") { return err }
        if let participants = msg.participants {
            for p in participants {
                if let err = validateNonNegativeInt(p, field: "participants") { return err }
            }
        }
        return nil
    }
}

private func validateWallClockMs(_ wallClockMs: Double?) -> (valid: Bool, value: Int64?) {
    guard let wallClockMs else { return (true, nil) }
    // IEEE-754 binary64 中 Double(Int64.max) 向上舍入到 2^63（9223372036854775808.0），
    // 严格小于 Double(Int64.max) 才能保证 Int64(rounded) 永不溢出触发运行时 trap。
    guard wallClockMs.isFinite, wallClockMs >= 0, wallClockMs < Double(Int64.max) else {
        return (false, nil)
    }
    let rounded = wallClockMs.rounded()
    guard rounded.isFinite, rounded >= 0, rounded < Double(Int64.max) else {
        return (false, nil)
    }
    return (true, Int64(rounded))
}

// MARK: - 生产只读证据采集与磁盘导出器

public final class RoomP7EvidenceExporter: @unchecked Sendable {
    public let device: RoomP7DeviceMetadata
    public let maxEvents: Int

    private let clock: @Sendable () -> UInt64
    private let wallClock: @Sendable () -> Date
    private let lock = NSLock()

    private var events: [RoomP7RecordedEvent] = []
    private var nextSeq: Int64 = 1
    private var lastTimestampNs: Int64?
    private var clockAnomalies: Int = 0
    private var truncated: Bool = false
    private var droppedEventCount: Int = 0
    private var rejectedEventCount: Int = 0

    public init(
        device: RoomP7DeviceMetadata,
        maxEvents: Int = RoomP7Format.defaultMaxEvents,
        clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        wallClock: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        try device.validate()
        guard maxEvents >= 1 else {
            throw RoomP7ExportError.invalidConfiguration("maxEvents must be >= 1")
        }
        self.device = device
        self.maxEvents = maxEvents
        self.clock = clock
        self.wallClock = wallClock
        self.events.reserveCapacity(min(maxEvents, 4096))
    }

    /// 线程安全、非阻塞地记录一条结构化事件（仅执行 O(1) 内存追加，不执行磁盘 I/O 或哈希）。
    @discardableResult
    public func record(
        _ payload: RoomP7EventPayload,
        at timestamp: RoomP7Timestamp? = nil,
        wallClockMs: Double? = nil
    ) -> RoomP7RecordOutcome {
        // 在锁外完成参数与隐私校验，避免拉长临界区
        let validatedWall = validateWallClockMs(wallClockMs)
        guard validatedWall.valid else {
            lock.lock()
            rejectedEventCount += 1
            lock.unlock()
            return .rejected(.invalidWallClock)
        }
        var explicitNs: Int64?
        if let timestamp {
            guard let ns = timestamp.validatedNanoseconds() else {
                lock.lock()
                rejectedEventCount += 1
                lock.unlock()
                return .rejected(.invalidTimestamp)
            }
            explicitNs = ns
        }
        if let payloadError = validatePayload(payload) {
            lock.lock()
            rejectedEventCount += 1
            lock.unlock()
            return .rejected(payloadError)
        }

        lock.lock()
        defer { lock.unlock() }
        return recordLocked(payload, explicitNs: explicitNs, wallMs: validatedWall.value)
    }

    @discardableResult
    public func record(
        _ payload: RoomP7EventPayload,
        atNanoseconds timestampNs: UInt64,
        wallClockMs: Int64? = nil
    ) -> RoomP7RecordOutcome {
        if let wallClockMs, wallClockMs < 0 {
            lock.lock()
            rejectedEventCount += 1
            lock.unlock()
            return .rejected(.invalidWallClock)
        }
        guard timestampNs <= RoomP7Format.maxIntegerValue else {
            lock.lock()
            rejectedEventCount += 1
            lock.unlock()
            return .rejected(.invalidTimestamp)
        }
        if let payloadError = validatePayload(payload) {
            lock.lock()
            rejectedEventCount += 1
            lock.unlock()
            return .rejected(payloadError)
        }
        lock.lock()
        defer { lock.unlock() }
        return recordLocked(payload, explicitNs: Int64(timestampNs), wallMs: wallClockMs)
    }

    private func recordLocked(
        _ payload: RoomP7EventPayload,
        explicitNs: Int64?,
        wallMs: Int64?
    ) -> RoomP7RecordOutcome {
        let rawTimestampNs: Int64
        if let explicitNs {
            rawTimestampNs = explicitNs
        } else {
            let now = clock()
            guard now <= RoomP7Format.maxIntegerValue else {
                rejectedEventCount += 1
                return .rejected(.invalidTimestamp)
            }
            rawTimestampNs = Int64(now)
        }

        let isBackwardJump = lastTimestampNs.map { rawTimestampNs < $0 } ?? false
        if isBackwardJump {
            clockAnomalies += 1
        }
        if case .clockAnomaly = payload {
            clockAnomalies += 1
        }

        guard events.count < maxEvents else {
            truncated = true
            droppedEventCount += 1
            return .truncated(droppedTotal: droppedEventCount)
        }

        var regressionNs: Int64?
        let effectiveTimestampNs: Int64
        if let prev = lastTimestampNs, rawTimestampNs < prev {
            let delta = prev - rawTimestampNs
            regressionNs = delta
            effectiveTimestampNs = prev
            let anomalySeq = nextSeq
            nextSeq += 1
            events.append(RoomP7RecordedEvent(
                seq: anomalySeq,
                t: prev,
                tWallMs: nil,
                payload: .clockAnomaly(detail: "monotonic clock moved backwards by \(delta) ns")
            ))
            guard events.count < maxEvents else {
                truncated = true
                droppedEventCount += 1
                return .truncated(droppedTotal: droppedEventCount)
            }
        } else {
            effectiveTimestampNs = rawTimestampNs
            lastTimestampNs = effectiveTimestampNs
        }

        let seq = nextSeq
        nextSeq += 1
        events.append(RoomP7RecordedEvent(
            seq: seq,
            t: effectiveTimestampNs,
            tWallMs: wallMs,
            payload: payload
        ))

        if let regressionNs {
            return .recordedWithClockAnomaly(seq: seq, clampedTimestampNs: effectiveTimestampNs, regressionNs: regressionNs)
        }
        return .recorded(seq: seq, timestampNs: effectiveTimestampNs)
    }

    @discardableResult
    public func beginScenario(
        _ id: String,
        instance: Int,
        at timestamp: RoomP7Timestamp? = nil,
        wallClockMs: Double? = nil
    ) -> RoomP7RecordOutcome {
        record(.scenario(id: id, instance: instance, state: .begin), at: timestamp, wallClockMs: wallClockMs)
    }

    @discardableResult
    public func beginScenario(
        _ id: String,
        instance: Int,
        atNanoseconds timestampNs: UInt64,
        wallClockMs: Int64? = nil
    ) -> RoomP7RecordOutcome {
        record(.scenario(id: id, instance: instance, state: .begin), atNanoseconds: timestampNs, wallClockMs: wallClockMs)
    }

    @discardableResult
    public func endScenario(
        _ id: String,
        instance: Int,
        at timestamp: RoomP7Timestamp? = nil,
        wallClockMs: Double? = nil
    ) -> RoomP7RecordOutcome {
        record(.scenario(id: id, instance: instance, state: .end), at: timestamp, wallClockMs: wallClockMs)
    }

    @discardableResult
    public func endScenario(
        _ id: String,
        instance: Int,
        atNanoseconds timestampNs: UInt64,
        wallClockMs: Int64? = nil
    ) -> RoomP7RecordOutcome {
        record(.scenario(id: id, instance: instance, state: .end), atNanoseconds: timestampNs, wallClockMs: wallClockMs)
    }

    public func stats() -> RoomP7RecorderStats {
        lock.lock()
        defer { lock.unlock() }
        return RoomP7RecorderStats(
            eventCount: events.count,
            maxEvents: maxEvents,
            firstSeq: events.first?.seq,
            lastSeq: events.last?.seq,
            truncated: truncated,
            droppedEventCount: droppedEventCount,
            clockAnomalies: clockAnomalies,
            rejectedEventCount: rejectedEventCount
        )
    }

    /// 持锁拷贝只读快照，立即放锁后编码 device.json / events.jsonl / integrity.json 并计算纯 Swift SHA-256。
    public func renderBundle(writtenAt: String? = nil) throws -> RoomP7RenderedBundle {
        let stamp: String
        if let writtenAt {
            guard !writtenAt.isEmpty, writtenAt.count <= RoomP7Format.maxStringLength,
                  RoomP7PrivacyGuard.firstPrivacyViolation(in: writtenAt) == nil else {
                throw RoomP7ExportError.invalidConfiguration("invalid writtenAt timestamp")
            }
            stamp = writtenAt
        } else {
            stamp = RoomP7ISO8601UTC.format(wallClock())
        }

        // 只在极短临界区内拷贝只读快照，绝不持锁序列化或算哈希
        lock.lock()
        let snapshotEvents = events
        let snapshotTruncated = truncated
        let snapshotClockAnomalies = clockAnomalies
        let snapshotDropped = droppedEventCount
        lock.unlock()

        let deviceText = try device.toJSONValue(defaultCapturedAt: stamp).encodeCanonical() + "\n"
        let deviceData = Data(deviceText.utf8)
        let deviceSHA = RoomP7SHA256.hexDigest(deviceData)

        var eventsBytes = Data()
        eventsBytes.reserveCapacity(snapshotEvents.count * 128)
        var eventsHasher = RoomP7SHA256()
        for entry in snapshotEvents {
            let line = try entry.toJSONValue().encodeCanonical() + "\n"
            let lineData = Data(line.utf8)
            eventsBytes.append(lineData)
            eventsHasher.update(lineData)
        }
        let eventsSHA = eventsHasher.finalizeHex()
        let firstSeq = snapshotEvents.first?.seq
        let lastSeq = snapshotEvents.last?.seq

        let integrityObj: RoomP7JSONValue = .object([
            "clockAnomalies": .int(Int64(snapshotClockAnomalies)),
            "files": .object([
                "device.json": .object([
                    "bytes": .int(Int64(deviceData.count)),
                    "sha256": .string(deviceSHA),
                ]),
                "events.jsonl": .object([
                    "bytes": .int(Int64(eventsBytes.count)),
                    "lines": .int(Int64(snapshotEvents.count)),
                    "sha256": .string(eventsSHA),
                ]),
            ]),
            "firstSeq": firstSeq.map { .int($0) } ?? .null,
            "format": .string(RoomP7Format.integrityFormat),
            "label": .string(device.label),
            "lastSeq": lastSeq.map { .int($0) } ?? .null,
            "testRunID": .string(device.testRunID),
            "truncated": .bool(snapshotTruncated),
            "version": .int(Int64(RoomP7Format.version)),
            "writtenAt": .string(stamp),
        ])
        let integrityText = try integrityObj.encodeCanonical() + "\n"
        let integrityData = Data(integrityText.utf8)

        return RoomP7RenderedBundle(
            deviceJSON: deviceData,
            eventsJSONL: eventsBytes,
            integrityJSON: integrityData,
            deviceSHA256: deviceSHA,
            eventsSHA256: eventsSHA,
            lineCount: snapshotEvents.count,
            firstSeq: firstSeq,
            lastSeq: lastSeq,
            truncated: snapshotTruncated,
            clockAnomalies: snapshotClockAnomalies,
            droppedEventCount: snapshotDropped,
            writtenAt: stamp
        )
    }

    /// 将当前证据快照原子导出到目录（device.json + events.jsonl + integrity.json）。
    /// 不跟随符号链接；导出期间不阻塞并发调用方的 record(...)。
    public func export(
        to directoryURL: URL,
        overwrite: Bool = false,
        writtenAt: String? = nil,
        fileManager: FileManager = .default
    ) throws -> RoomP7ExportResult {
        let rendered = try renderBundle(writtenAt: writtenAt)
        let targetURL = directoryURL.standardizedFileURL

        // 拒绝符号链接目标
        if let attrs = try? fileManager.attributesOfItem(atPath: targetURL.path),
           let type = attrs[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            throw RoomP7ExportError.symlinkRefused(targetURL.lastPathComponent)
        }

        let parentURL = targetURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
        } catch {
            throw RoomP7ExportError.ioFailed("failed to create parent directory: \(error.localizedDescription)")
        }

        var isDir: ObjCBool = false
        let exists = fileManager.fileExists(atPath: targetURL.path, isDirectory: &isDir)
        if exists {
            if !overwrite {
                throw RoomP7ExportError.destinationAlreadyExists(targetURL.lastPathComponent)
            }
            guard isDir.boolValue else {
                throw RoomP7ExportError.ioFailed("destination exists and is not a directory")
            }
            for name in ["device.json", "events.jsonl", "integrity.json"] {
                let candidate = targetURL.appendingPathComponent(name)
                if let attrs = try? fileManager.attributesOfItem(atPath: candidate.path),
                   let type = attrs[.type] as? FileAttributeType,
                   type == .typeSymbolicLink {
                    throw RoomP7ExportError.symlinkRefused(name)
                }
            }
            do {
                try rendered.deviceJSON.write(to: targetURL.appendingPathComponent("device.json"), options: .atomic)
                try rendered.eventsJSONL.write(to: targetURL.appendingPathComponent("events.jsonl"), options: .atomic)
                try rendered.integrityJSON.write(to: targetURL.appendingPathComponent("integrity.json"), options: .atomic)
            } catch {
                throw RoomP7ExportError.ioFailed("failed to write bundle files: \(error.localizedDescription)")
            }
        } else {
            let stagingURL = parentURL.appendingPathComponent(".p7-export-\(UUID().uuidString.lowercased()).tmp", isDirectory: true)
            var moved = false
            defer {
                if !moved {
                    try? fileManager.removeItem(at: stagingURL)
                }
            }
            do {
                try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: false)
                try rendered.deviceJSON.write(to: stagingURL.appendingPathComponent("device.json"), options: .atomic)
                try rendered.eventsJSONL.write(to: stagingURL.appendingPathComponent("events.jsonl"), options: .atomic)
                try rendered.integrityJSON.write(to: stagingURL.appendingPathComponent("integrity.json"), options: .atomic)
                try fileManager.moveItem(at: stagingURL, to: targetURL)
                moved = true
            } catch {
                throw RoomP7ExportError.ioFailed("failed atomic bundle export: \(error.localizedDescription)")
            }
        }

        return RoomP7ExportResult(
            directoryURL: targetURL,
            deviceFileURL: targetURL.appendingPathComponent("device.json"),
            eventsFileURL: targetURL.appendingPathComponent("events.jsonl"),
            integrityFileURL: targetURL.appendingPathComponent("integrity.json"),
            deviceBytes: rendered.deviceJSON.count,
            eventsBytes: rendered.eventsJSONL.count,
            integrityBytes: rendered.integrityJSON.count,
            deviceSHA256: rendered.deviceSHA256,
            eventsSHA256: rendered.eventsSHA256,
            lineCount: rendered.lineCount,
            firstSeq: rendered.firstSeq,
            lastSeq: rendered.lastSeq,
            truncated: rendered.truncated,
            clockAnomalies: rendered.clockAnomalies,
            droppedEventCount: rendered.droppedEventCount,
            writtenAt: rendered.writtenAt
        )
    }

    /// 本地离线完整性自检（三平台不依赖外部 Python）：核对三个文件存在、非符号链接、SHA-256、字节数、行数、未截断且零时钟异常。
    public static func verifyExportDirectory(
        _ directoryURL: URL,
        expectedTestRunID: String? = nil,
        expectedLabel: String? = nil,
        fileManager: FileManager = .default
    ) -> RoomP7VerificationResult {
        var problems: [String] = []
        let names = ["device.json", "events.jsonl", "integrity.json"]
        for name in names {
            let fileURL = directoryURL.appendingPathComponent(name)
            guard let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path) else {
                problems.append("missing \(name)")
                continue
            }
            if (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                problems.append("\(name) is a symbolic link")
            }
        }
        guard problems.isEmpty else {
            return RoomP7VerificationResult(isValid: false, problems: problems)
        }

        guard let deviceData = try? Data(contentsOf: directoryURL.appendingPathComponent("device.json")),
              let eventsData = try? Data(contentsOf: directoryURL.appendingPathComponent("events.jsonl")),
              let integrityData = try? Data(contentsOf: directoryURL.appendingPathComponent("integrity.json")) else {
            return RoomP7VerificationResult(isValid: false, problems: ["failed to read bundle files"])
        }

        struct IntegrityFileEntry: Decodable {
            let sha256: String
            let bytes: Int
            let lines: Int?
        }
        struct IntegrityDocument: Decodable {
            let format: String
            let version: Int
            let label: String
            let testRunID: String
            let files: [String: IntegrityFileEntry]
            let firstSeq: Int64?
            let lastSeq: Int64?
            let truncated: Bool
            let clockAnomalies: Int
            let writtenAt: String
        }

        let integrity: IntegrityDocument
        do {
            integrity = try JSONDecoder().decode(IntegrityDocument.self, from: integrityData)
        } catch {
            return RoomP7VerificationResult(isValid: false, problems: ["integrity.json is invalid or missing required typed fields"])
        }

        if integrity.format != RoomP7Format.integrityFormat || integrity.version != RoomP7Format.version {
            problems.append("integrity.json format or version mismatch")
        }
        if let expectedTestRunID, integrity.testRunID != expectedTestRunID {
            problems.append("integrity.json testRunID mismatch")
        }
        if let expectedLabel, integrity.label != expectedLabel {
            problems.append("integrity.json label mismatch")
        }
        if integrity.truncated {
            problems.append("bundle marked truncated=true")
        }
        if integrity.clockAnomalies != 0 {
            problems.append("bundle recorded \(integrity.clockAnomalies) clock anomalies")
        }

        if let eventsEntry = integrity.files["events.jsonl"] {
            let actualSHA = RoomP7SHA256.hexDigest(eventsData)
            let actualLines = eventsData.reduce(into: 0) { if $1 == 0x0A { $0 += 1 } }
            if eventsEntry.sha256 != actualSHA {
                problems.append("events.jsonl sha256 mismatch")
            }
            if eventsEntry.bytes != eventsData.count {
                problems.append("events.jsonl byte length mismatch")
            }
            if eventsEntry.lines != actualLines {
                problems.append("events.jsonl line count mismatch")
            }
            if !eventsData.isEmpty && eventsData.last != 0x0A {
                problems.append("events.jsonl missing trailing newline")
            }
            if actualLines == 0 {
                if integrity.firstSeq != nil || integrity.lastSeq != nil {
                    problems.append("empty events.jsonl must have null firstSeq/lastSeq")
                }
            } else if integrity.firstSeq != 1 || integrity.lastSeq != Int64(actualLines) {
                problems.append("integrity.json firstSeq/lastSeq inconsistent with line count")
            }
        } else {
            problems.append("integrity.json missing files['events.jsonl']")
        }
        if let deviceEntry = integrity.files["device.json"] {
            let actualSHA = RoomP7SHA256.hexDigest(deviceData)
            if deviceEntry.sha256 != actualSHA {
                problems.append("device.json sha256 mismatch")
            }
            if deviceEntry.bytes != deviceData.count {
                problems.append("device.json byte length mismatch")
            }
        } else {
            problems.append("integrity.json missing files['device.json']")
        }

        return RoomP7VerificationResult(isValid: problems.isEmpty, problems: problems)
    }
}
