import Foundation

// MARK: - 不可信外部数据（防提示词注入边界，ADR-0022）
//
// 机器人控制台输出、NT4 字符串、CAN 诊断文本都是外部输入，可能夹带针对 AI 的指令（提示词注入）、
// 终端转义序列或双向覆盖字符。它们进入 CLI 输出、IPC 帧与审计日志之前一律经这里封装：
// - 字段显式标 untrusted: true，并带上来源、是否截断、原始字节数；
// - 单字段有字节上限，按 UTF-8 字符边界截断，不切出半个字符；
// - 控制字符转成可见的 \uXXXX 写法：转义序列失效，取证信息保留。

public struct AIUntrustedData: Sendable, Equatable {
    /// 外部文本的来源。进输出字段，方便人或工具判断该拿它当什么。
    public enum Source: String, Sendable, CaseIterable {
        case robotConsoleStdout = "robot.console.stdout"
        case robotConsoleStderr = "robot.console.stderr"
        case nt4String = "nt4.string"
        case nt4Topic = "nt4.topic"
        case canDiagnostic = "can.diagnostic"
        case logMetadata = "log.metadata"
    }

    /// 单字段默认上限，16 KiB。
    public static let defaultMaximumBytes = 16 * 1024
    /// 调用方最多能申请到的上限，64 KiB。再大的申请也按这个数截。
    public static let absoluteMaximumBytes = 64 * 1024

    public let source: Source
    public let truncated: Bool
    /// 封装前的 UTF-8 字节数，截断后仍然记录完整长度。
    public let originalByteCount: Int
    /// 转义并截断之后的文本。
    public let text: String

    public init(_ text: String, source: Source, maximumBytes: Int = AIUntrustedData.defaultMaximumBytes) {
        let cap = min(max(1, maximumBytes), Self.absoluteMaximumBytes)
        let result = Self.sanitized(text, maximumBytes: cap)
        self.source = source
        self.text = result.text
        self.truncated = result.truncated
        self.originalByteCount = text.utf8.count
    }

    /// 从原始字节构造（控制台输出一类的字节流）：非法 UTF-8 按替换字符解码，不崩溃。
    public init(bytes: [UInt8], source: Source, maximumBytes: Int = AIUntrustedData.defaultMaximumBytes) {
        let cap = min(max(1, maximumBytes), Self.absoluteMaximumBytes)
        let result = Self.sanitized(String(decoding: bytes, as: UTF8.self), maximumBytes: cap)
        self.source = source
        self.text = result.text
        self.truncated = result.truncated
        // 记的是原始字节数：非法 UTF-8 换成替换字符之后会变长，不能用解码后的长度
        self.originalByteCount = bytes.count
    }

    public var json: AIJSON {
        return [
            "untrusted": true,
            "source": .string(source.rawValue),
            "truncated": .bool(truncated),
            "originalByteCount": .int(Int64(originalByteCount)),
            "text": .string(text),
        ]
    }

    /// 从 IPC 帧还原。文本在这里再转义一遍：发送方没转义干净也不会把控制字符放出来。
    public init?(json: AIJSON) {
        guard json["untrusted"].boolValue == true,
              let sourceRaw = json["source"].stringValue, let source = Source(rawValue: sourceRaw),
              let text = json["text"].stringValue else { return nil }
        let result = Self.sanitized(text, maximumBytes: Self.absoluteMaximumBytes)
        let claimed = json["originalByteCount"].intValue ?? Int64(text.utf8.count)
        self.source = source
        self.text = result.text
        self.truncated = result.truncated || json["truncated"].boolValue == true
        self.originalByteCount = Int(max(Int64(text.utf8.count), claimed))
    }

    /// 只做转义与截断，不封装。审计日志里的自由文本字段走这里。
    public static func sanitizedText(_ text: String, maximumBytes: Int) -> String {
        sanitized(text, maximumBytes: max(1, maximumBytes)).text
    }

    /// 只做转义，不限长度。给已知不长的字段用。
    public static func escapeControlCharacters(in text: String) -> String {
        sanitized(text, maximumBytes: nil).text
    }

    // MARK: 内部

    /// 哪些码位要转义成可见写法：
    /// - C0 控制字符（保留制表与换行）、DEL、C1 控制字符（含 CSI，终端转义序列靠它起头）；
    /// - 零宽字符与双向控制（U+200B–200F、U+202A–202E、U+2060–2064、U+2066–2069）：能把文字伪装成另一个样子；
    /// - BOM、interlinear annotation（U+FEFF、U+FFF9–FFFB）与 tag 字符（U+E0000–E007F）：不可见。
    static func needsEscaping(_ value: UInt32) -> Bool {
        switch value {
        case 0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F...0x9F: return true
        case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069: return true
        case 0xFEFF, 0xFFF9...0xFFFB, 0xE0000...0xE007F: return true
        default: return false
        }
    }

    static func escaped(_ value: UInt32) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        if value <= 0xFFFF {
            return String(decoding: [0x5C, 0x75, hex[Int(value >> 12)], hex[Int(value >> 8 & 0xF)],
                                     hex[Int(value >> 4 & 0xF)], hex[Int(value & 0xF)]], as: UTF8.self)
        }
        var digits: [UInt8] = []
        var shift: UInt32 = 20
        while shift > 0, value >> shift == 0 { shift -= 4 }
        while true {
            digits.append(hex[Int(value >> shift & 0xF)])
            if shift == 0 { break }
            shift -= 4
        }
        return "\\u{" + String(decoding: digits, as: UTF8.self) + "}"
    }

    /// 一次扫描完成转义与截断。回车换行合并成一个换行，孤立的回车转义。
    static func sanitized(_ text: String, maximumBytes: Int?) -> (text: String, truncated: Bool) {
        var out = ""
        var outBytes = 0
        var pendingCR = false
        var stopped = false
        let scalars = text.unicodeScalars
        var runStart = scalars.startIndex
        var cursor = scalars.startIndex

        func emit(_ piece: String) -> Bool {
            let width = piece.utf8.count
            if let maximumBytes, outBytes + width > maximumBytes {
                stopped = true
                return false
            }
            out += piece
            outBytes += width
            return true
        }
        // 一段不含需要转义字符的连续文本：放得下就整段追加，放不下再按字符截断
        func emitRun(_ slice: String.UnicodeScalarView.SubSequence) -> Bool {
            if emit(String(slice)) { return true }
            for scalar in slice {
                if !emit(String(scalar)) { return false }
            }
            return true
        }

        while cursor < scalars.endIndex {
            let scalar = scalars[cursor]
            let next = scalars.index(after: cursor)
            if pendingCR {
                pendingCR = false
                let merged = scalar.value == 0x0A
                if !emit(merged ? "\n" : escaped(0x0D)) { break }
                if merged {
                    runStart = next
                    cursor = next
                    continue
                }
            }
            if scalar.value == 0x0D {
                if !emitRun(scalars[runStart..<cursor]) { break }
                runStart = next
                pendingCR = true
                cursor = next
                continue
            }
            if needsEscaping(scalar.value) {
                if !emitRun(scalars[runStart..<cursor]) { break }
                if !emit(escaped(scalar.value)) { break }
                runStart = next
            }
            cursor = next
        }
        if !stopped { _ = emitRun(scalars[runStart..<cursor]) }
        if !stopped, pendingCR { _ = emit(escaped(0x0D)) }
        return (out, stopped)
    }
}
