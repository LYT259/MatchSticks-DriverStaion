import Foundation

// MARK: - AIJSON：AI 内核统一的 JSON 值与编解码器
//
// 为什么不用 JSONSerialization / JSONDecoder：
// - 握手令牌、策略档位、审计记录、CLI 输出都靠这些字段判定，同一份字节在三端必须解出同一个值。
//   系统实现在数字、布尔与重复键的处理上互有差异，这里只留一种行为。
// - 输入来自本机 IPC、NT4 服务端与日志文件，全部不可信。解析器限制嵌套深度与数字长度，
//   拒绝重复键与裸控制字符，坏输入返回明确错误，不崩溃，也不被静默改写。
// - 输出按键排序、单行紧凑编码，stdout 契约（每行一个合法 JSON）因此可以逐字节断言。

/// JSON 值。整数与小数分开存，`1` 与 `1.0` 不相等。
public indirect enum AIJSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([AIJSON])
    case object([String: AIJSON])
}

// MARK: 解码错误

public enum AIJSONDecodeError: Error, Sendable, Equatable, CustomStringConvertible {
    /// 输入为空
    case empty
    /// 不是合法 UTF-8
    case invalidUTF8
    /// 该偏移处出现了 JSON 不允许的字节；偏移等于长度表示输入在中间截断
    case unexpectedCharacter(Int)
    /// 字符串里出现了未经转义的控制字符（小于 0x20）
    case controlCharacterInString(Int)
    /// 转义序列不合法，含孤立的 UTF-16 代理项
    case invalidEscape(Int)
    /// 数字不符合 JSON 文法，或长到失去意义
    case invalidNumber(Int)
    /// 数字超出可表示范围（如 1e999）
    case numberOutOfRange(Int)
    /// 同一对象里出现重复键
    case duplicateKey(String, Int)
    /// 嵌套超过深度上限
    case nestingTooDeep(Int)
    /// 顶层值之后还有多余内容
    case trailingData(Int)

    public var description: String {
        switch self {
        case .empty: return "empty input"
        case .invalidUTF8: return "invalid UTF-8"
        case .unexpectedCharacter(let offset): return "unexpected character at byte \(offset)"
        case .controlCharacterInString(let offset): return "raw control character in string at byte \(offset)"
        case .invalidEscape(let offset): return "invalid escape at byte \(offset)"
        case .invalidNumber(let offset): return "invalid number at byte \(offset)"
        case .numberOutOfRange(let offset): return "number out of range at byte \(offset)"
        case .duplicateKey(let key, let offset): return "duplicate key \"\(key)\" at byte \(offset)"
        case .nestingTooDeep(let offset): return "nesting too deep at byte \(offset)"
        case .trailingData(let offset): return "trailing data at byte \(offset)"
        }
    }
}

// MARK: 解码

public extension AIJSON {
    /// 默认嵌套深度上限。协议帧、策略与审计记录都在十层以内，64 足够且远低于栈深。
    static let defaultMaximumDepth = 64
    /// 数字字面量的字节上限。超长数字串在系统转换里是二次方开销，超过上限直接判非法。
    static let maximumNumberBytes = 80

    static func decode(_ data: Data, maxDepth: Int = AIJSON.defaultMaximumDepth) throws -> AIJSON {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { throw AIJSONDecodeError.empty }
        // 先整体按字节校验 UTF-8。不能拿 String(decoding:) 修复后的长度来判断：它把一段非法序列换成 3 字节的 U+FFFD，
        // 截断的 4 字节序列（剩 3 字节）、过长编码、UTF-8 形式的代理项本来就是 3 字节，换完长度不变，会漏过去。
        guard AIJSON.isValidUTF8(bytes) else { throw AIJSONDecodeError.invalidUTF8 }
        var parser = AIJSONParser(bytes: bytes, maxDepth: max(1, maxDepth))
        parser.skipWhitespace()
        // 只有空白的输入与空输入是一回事
        if parser.index == bytes.count { throw AIJSONDecodeError.empty }
        let value = try parser.parseValue(depth: 1)
        parser.skipWhitespace()
        if parser.index != bytes.count { throw AIJSONDecodeError.trailingData(parser.index) }
        return value
    }

    static func decode(_ text: String, maxDepth: Int = AIJSON.defaultMaximumDepth) throws -> AIJSON {
        try decode(Data(text.utf8), maxDepth: maxDepth)
    }
}

public extension AIJSON {
    /// 严格按字节校验 UTF-8（RFC 3629）：拒绝孤立的续字节、过长编码、UTF-8 形式的 UTF-16 代理项、
    /// 超出 U+10FFFF 的码点、被截断的序列，以及 5 字节以上的旧写法。不依赖平台上的解码器怎么修复坏输入。
    static func isValidUTF8(_ bytes: [UInt8]) -> Bool {
        var index = 0
        while index < bytes.count {
            let lead = bytes[index]
            if lead < 0x80 { index += 1; continue }
            // 首字节之后还有几个续字节，以及首字节携带的低几位
            let rest: Int
            var code: UInt32
            switch lead {
            case 0xC2...0xDF: rest = 1; code = UInt32(lead & 0x1F)
            case 0xE0...0xEF: rest = 2; code = UInt32(lead & 0x0F)
            case 0xF0...0xF4: rest = 3; code = UInt32(lead & 0x07)
            default: return false   // 0x80...0xBF 孤立的续字节；0xC0、0xC1 只能表示过长编码；0xF5 以上超出 U+10FFFF
            }
            guard index + rest < bytes.count else { return false }
            for offset in 1...rest {
                let byte = bytes[index + offset]
                guard byte & 0xC0 == 0x80 else { return false }
                code = code << 6 | UInt32(byte & 0x3F)
            }
            // rest 是续字节数：2 表示 3 字节序列，3 表示 4 字节序列
            switch rest {
            case 2 where code < 0x800 || (code >= 0xD800 && code <= 0xDFFF): return false
            case 3 where code < 0x10000 || code > 0x10FFFF: return false
            default: break
            }
            index += rest + 1
        }
        return true
    }
}

private struct AIJSONParser {
    let bytes: [UInt8]
    var index = 0
    let maxDepth: Int

    init(bytes: [UInt8], maxDepth: Int) {
        self.bytes = bytes
        self.maxDepth = maxDepth
    }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    static func isHexDigit(_ byte: UInt8) -> Bool {
        isDigit(byte) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    mutating func skipWhitespace() {
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 } else { break }
        }
    }

    mutating func parseValue(depth: Int) throws -> AIJSON {
        guard index < bytes.count else { throw AIJSONDecodeError.unexpectedCharacter(index) }
        switch bytes[index] {
        case 0x7B: return try parseObject(depth: depth)       // {
        case 0x5B: return try parseArray(depth: depth)        // [
        case 0x22: return .string(try parseString())          // "
        case 0x74: try expectLiteral("true"); return .bool(true)
        case 0x66: try expectLiteral("false"); return .bool(false)
        case 0x6E: try expectLiteral("null"); return .null
        case 0x2D, 0x30...0x39: return try parseNumber()      // - 或数字
        default: throw AIJSONDecodeError.unexpectedCharacter(index)
        }
    }

    private mutating func expectLiteral(_ literal: String) throws {
        for expected in Array(literal.utf8) {
            guard index < bytes.count, bytes[index] == expected else {
                throw AIJSONDecodeError.unexpectedCharacter(index)
            }
            index += 1
        }
    }

    mutating func parseString() throws -> String {
        // 进入时 bytes[index] 是开头的引号
        index += 1
        let start = index
        var hasEscape = false
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x22 {
                let raw = bytes[start..<index]
                index += 1
                return hasEscape ? try Self.unescape(raw, bytes: bytes) : String(decoding: raw, as: UTF8.self)
            }
            if byte == 0x5C {
                hasEscape = true
                index += 2
                continue
            }
            if byte < 0x20 { throw AIJSONDecodeError.controlCharacterInString(index) }
            index += 1
        }
        // 走到这里说明引号没闭合
        throw AIJSONDecodeError.unexpectedCharacter(index)
    }

    private static func unescape(_ raw: ArraySlice<UInt8>, bytes: [UInt8]) throws -> String {
        var out: [UInt8] = []
        var cursor = raw.startIndex
        while cursor < raw.endIndex {
            let byte = raw[cursor]
            if byte != 0x5C { out.append(byte); cursor += 1; continue }
            let escapeStart = cursor
            cursor += 1
            guard cursor < raw.endIndex else { throw AIJSONDecodeError.invalidEscape(escapeStart) }
            switch raw[cursor] {
            case 0x22: out.append(0x22); cursor += 1                        // \"   "
            case 0x5C: out.append(0x5C); cursor += 1                        // \\
            case 0x2F: out.append(0x2F); cursor += 1                        // \/
            case 0x62: out.append(0x08); cursor += 1                        // \b
            case 0x66: out.append(0x0C); cursor += 1                        // \f
            case 0x6E: out.append(0x0A); cursor += 1                        // \n
            case 0x72: out.append(0x0D); cursor += 1                        // \r
            case 0x74: out.append(0x09); cursor += 1                        // \t
            case 0x75:                                                     // \uXXXX
                let first = try Self.hex4(in: bytes, startingAt: cursor + 1)
                var scalar = first.value
                cursor = first.next
                if scalar >= 0xD800 && scalar <= 0xDBFF {
                    // 高代理项必须紧跟一个低代理项；孤立的代理项不是合法的 Unicode 标量
                    guard cursor + 1 < raw.endIndex, raw[cursor] == 0x5C, raw[cursor + 1] == 0x75 else {
                        throw AIJSONDecodeError.invalidEscape(escapeStart)
                    }
                    let second = try Self.hex4(in: bytes, startingAt: cursor + 2)
                    guard second.value >= 0xDC00 && second.value <= 0xDFFF else {
                        throw AIJSONDecodeError.invalidEscape(escapeStart)
                    }
                    scalar = 0x10000 + ((scalar - 0xD800) << 10) + (second.value - 0xDC00)
                    cursor = second.next
                } else if scalar >= 0xDC00 && scalar <= 0xDFFF {
                    throw AIJSONDecodeError.invalidEscape(escapeStart)
                }
                out.append(contentsOf: Unicode.Scalar(scalar)!.utf8)
            default:
                throw AIJSONDecodeError.invalidEscape(escapeStart)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hex4(in bytes: [UInt8], startingAt start: Int) throws -> (value: UInt32, next: Int) {
        var value: UInt32 = 0
        var cursor = start
        for _ in 0..<4 {
            guard cursor < bytes.count, Self.isHexDigit(bytes[cursor]) else {
                throw AIJSONDecodeError.invalidEscape(start - 1)
            }
            let byte = bytes[cursor]
            if Self.isDigit(byte) { value = value << 4 | UInt32(byte - 0x30) }
            else if byte >= 0x41 && byte <= 0x46 { value = value << 4 | UInt32(byte - 0x41 + 10) }
            else { value = value << 4 | UInt32(byte - 0x61 + 10) }
            cursor += 1
        }
        return (value, cursor)
    }

    private mutating func parseNumber() throws -> AIJSON {
        let start = index
        if bytes[index] == 0x2D { index += 1 }
        guard index < bytes.count else { throw AIJSONDecodeError.invalidNumber(start) }
        if bytes[index] == 0x30 {
            index += 1
        } else if Self.isDigit(bytes[index]) {
            while index < bytes.count, Self.isDigit(bytes[index]) { index += 1 }
        } else {
            throw AIJSONDecodeError.invalidNumber(index)
        }
        var integral = true
        if index < bytes.count, bytes[index] == 0x2E {
            integral = false
            index += 1
            let fractionStart = index
            while index < bytes.count, Self.isDigit(bytes[index]) { index += 1 }
            if index == fractionStart { throw AIJSONDecodeError.invalidNumber(index) }
        }
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {   // e 或 E
            integral = false
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
            let exponentStart = index
            while index < bytes.count, Self.isDigit(bytes[index]) { index += 1 }
            if index == exponentStart { throw AIJSONDecodeError.invalidNumber(index) }
        }
        guard index - start <= AIJSON.maximumNumberBytes else { throw AIJSONDecodeError.invalidNumber(start) }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        if integral, let value = Int64(text) { return .int(value) }
        guard let value = Double(text), value.isFinite else { throw AIJSONDecodeError.numberOutOfRange(start) }
        return .double(value)
    }

    private mutating func parseArray(depth: Int) throws -> AIJSON {
        guard depth <= maxDepth else { throw AIJSONDecodeError.nestingTooDeep(index) }
        index += 1
        var items: [AIJSON] = []
        skipWhitespace()
        if index < bytes.count, bytes[index] == 0x5D { index += 1; return .array(items) }
        while true {
            skipWhitespace()
            items.append(try parseValue(depth: depth + 1))
            skipWhitespace()
            guard index < bytes.count else { throw AIJSONDecodeError.unexpectedCharacter(index) }
            if bytes[index] == 0x2C { index += 1; continue }
            if bytes[index] == 0x5D { index += 1; return .array(items) }
            throw AIJSONDecodeError.unexpectedCharacter(index)
        }
    }

    private mutating func parseObject(depth: Int) throws -> AIJSON {
        guard depth <= maxDepth else { throw AIJSONDecodeError.nestingTooDeep(index) }
        index += 1
        var members: [String: AIJSON] = [:]
        skipWhitespace()
        if index < bytes.count, bytes[index] == 0x7D { index += 1; return .object(members) }
        while true {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x22 else {
                throw AIJSONDecodeError.unexpectedCharacter(index)
            }
            let keyStart = index
            let key = try parseString()
            // 重复键一律拒绝：不同解析器对「取前一个还是后一个」不一致，令牌与版本字段不能有第二种读法
            if members[key] != nil { throw AIJSONDecodeError.duplicateKey(key, keyStart) }
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x3A else {
                throw AIJSONDecodeError.unexpectedCharacter(index)
            }
            index += 1
            skipWhitespace()
            members[key] = try parseValue(depth: depth + 1)
            skipWhitespace()
            guard index < bytes.count else { throw AIJSONDecodeError.unexpectedCharacter(index) }
            if bytes[index] == 0x2C { index += 1; continue }
            if bytes[index] == 0x7D { index += 1; return .object(members) }
            throw AIJSONDecodeError.unexpectedCharacter(index)
        }
    }
}

// MARK: 编码

public extension AIJSON {
    /// 紧凑单行编码，键按字典序。NaN 与无穷大在 JSON 里没有写法，一律写成 null。
    static func encode(_ value: AIJSON) -> Data {
        Data(encodeToString(value).utf8)
    }

    static func encodeToString(_ value: AIJSON) -> String {
        var out = ""
        value.write(to: &out)
        return out
    }

    /// 编码并补上换行（NDJSON 的一行）
    static func encodeLine(_ value: AIJSON) -> Data {
        Data((encodeToString(value) + "\n").utf8)
    }

    private func write(to out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .int(let value): out += String(value)
        case .double(let value): out += value.isFinite ? value.description : "null"
        case .string(let value): AIJSON.appendEscaped(value, to: &out)
        case .array(let items):
            out += "["
            for (position, item) in items.enumerated() {
                if position > 0 { out += "," }
                item.write(to: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (position, key) in members.keys.sorted().enumerated() {
                if position > 0 { out += "," }
                AIJSON.appendEscaped(key, to: &out)
                out += ":"
                members[key]!.write(to: &out)
            }
            out += "}"
        }
    }

    private static func appendEscaped(_ text: String, to out: inout String) {
        out += "\""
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
                // 其余 C0 控制字符：输出合法 JSON 的同时保证一行里不会出现原始换行以外的控制字节
                let hex = Array("0123456789ABCDEF".utf8)
                out += "\\u00"
                out.unicodeScalars.append(Unicode.Scalar(hex[Int(scalar.value >> 4)]))
                out.unicodeScalars.append(Unicode.Scalar(hex[Int(scalar.value & 0x0F)]))
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }
}

// MARK: 取值

public extension AIJSON {
    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    /// 只认整数；`1.0` 不算
    var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    /// 整数与小数都接受，非有限值不接受
    var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value.isFinite ? value : nil
        default: return nil
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var arrayValue: [AIJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: AIJSON]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// 对象取键。不是对象或没有这个键时得到 null，调用方按 null 判断。
    subscript(key: String) -> AIJSON {
        objectValue?[key] ?? .null
    }

    /// 数组取下标。越界或不是数组时得到 null。
    subscript(index: Int) -> AIJSON {
        guard let items = arrayValue, items.indices.contains(index) else { return .null }
        return items[index]
    }
}

// MARK: 字面量（写 schema 与测试时直接用 JSON 的样子）

extension AIJSON: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
                  ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
                  ExpressibleByDictionaryLiteral, CustomStringConvertible {
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: AIJSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, AIJSON)...) {
        var members: [String: AIJSON] = [:]
        for (key, value) in elements { members[key] = value }
        self = .object(members)
    }

    public var description: String { AIJSON.encodeToString(self) }
}
