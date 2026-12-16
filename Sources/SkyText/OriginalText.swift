import Foundation

/// 编辑器的坐标是 UTF-16，保存的却是文件原字节。替换时只对插入的文字编码，未编辑的部分直接保留。
public struct OriginalText: Sendable {
    public enum Issue: LocalizedError {
        case unreadable, invalidRange, unencodable, verificationFailed

        public var errorDescription: String? {
            switch self {
            case .unreadable: String(localized: "This file's text encoding could not be read.")
            case .invalidRange: String(localized: "The edit is outside the text or splits a Unicode character.")
            case .unencodable: String(localized: "This text cannot be written in the file's original encoding.")
            case .verificationFailed: String(localized: "The saved text did not match the edit.")
            }
        }
    }

    public struct Format: Codable, Equatable, Sendable {
        private let encodingValue: UInt
        public let hasBOM: Bool
        public var encoding: String.Encoding { String.Encoding(rawValue: encodingValue) }

        public init(encoding: String.Encoding, hasBOM: Bool) {
            encodingValue = encoding.rawValue
            self.hasBOM = hasBOM
        }

        fileprivate var bom: Data {
            guard hasBOM else { return Data() }
            switch encoding {
            case .utf8: return Data([0xEF, 0xBB, 0xBF])
            case .utf16LittleEndian: return Data([0xFF, 0xFE])
            case .utf16BigEndian: return Data([0xFE, 0xFF])
            default: return Data()
            }
        }
    }

    public let format: Format
    public private(set) var text: String
    public private(set) var bytes: Data

    public init(_ bytes: Data) throws {
        guard let detected = TextEncodingSniffer.decode(bytes) else { throw Issue.unreadable }
        try self.init(bytes, format: Format(encoding: detected.encoding, hasBOM: detected.byteOrderMark))
    }

    /// 恢复副本显式带编码，因为一份 GB18030 文件删掉汉字后可能也恰好是合法 UTF-8。
    public init(_ bytes: Data, format: Format) throws {
        guard let text = Self.decode(bytes, format: format) else { throw Issue.unreadable }
        self.format = format
        self.text = text
        self.bytes = Data(bytes)
    }

    public func verify(_ readBack: Data) throws {
        guard readBack == bytes,
              let decoded = Self.decode(readBack, format: format), decoded.utf8.elementsEqual(text.utf8)
        else { throw Issue.verificationFailed }
    }

    /// 只有键入的回车借用文件换行方式。粘贴和 AI 传来的片段按原样替换。
    public var returnKey: String {
        var ending: String?
        for character in text {
            let candidate = String(character)
            guard candidate == "\n" || candidate == "\r\n" || candidate == "\r" else { continue }
            if let ending, ending != candidate { return "\n" }
            ending = candidate
        }
        return ending ?? "\n"
    }

    public func substring(in range: NSRange) throws -> String {
        _ = try scalarIndices(range)
        return (text as NSString).substring(with: range)
    }

    public mutating func replace(_ range: NSRange, with replacement: String) throws {
        let (start, end) = try scalarIndices(range)
        if (text as NSString).substring(with: range).utf8.elementsEqual(replacement.utf8) { return }
        let offsets: Range<Int>
        switch format.encoding {
        case .utf8:
            let lower = text.utf8.distance(from: text.utf8.startIndex, to: start)
            let upper = text.utf8.distance(from: text.utf8.startIndex, to: end)
            offsets = lower..<upper
        case .utf16LittleEndian, .utf16BigEndian:
            offsets = (range.location * 2)..<(NSMaxRange(range) * 2)
        default:
            offsets = try gb18030Offsets(range)
        }
        // Foundation 的 GB18030 编码器会吃掉开头的 FEFF，用 ASCII 字节把它和文件标记区分开。
        let prefix = format.encoding == TextEncodingSniffer.gb18030 && replacement.unicodeScalars.first?.value == 0xFEFF ? "a" : ""
        guard let data = (prefix + replacement).data(using: format.encoding, allowLossyConversion: false) else { throw Issue.unencodable }
        let encoded = data.dropFirst(prefix.utf8.count)
        guard
              let decoded = Self.decode(encoded, format: Format(encoding: format.encoding, hasBOM: false)),
              decoded.utf8.elementsEqual(replacement.utf8) else { throw Issue.unencodable }
        let bomLength = format.bom.count
        bytes.replaceSubrange((bomLength + offsets.lowerBound)..<(bomLength + offsets.upperBound), with: encoded)
        text = (text as NSString).replacingCharacters(in: range, with: replacement)
    }

    private func scalarIndices(_ range: NSRange) throws -> (String.Index, String.Index) {
        let chars = text.utf16
        guard range.location >= 0, range.length >= 0, range.location <= chars.count,
              range.length <= chars.count - range.location else { throw Issue.invalidRange }
        let start = chars.index(chars.startIndex, offsetBy: range.location)
        let end = chars.index(start, offsetBy: range.length)
        // NSString 可切开组合字或 CRLF，但切开半个代理对会凭空造出 U+FFFD。
        guard let start = start.samePosition(in: text.utf8), let end = end.samePosition(in: text.utf8)
        else { throw Issue.invalidRange }
        return (start, end)
    }

    private func gb18030Offsets(_ range: NSRange) throws -> Range<Int> {
        var byte = 0
        var units = 0
        var start = 0
        for scalar in text.unicodeScalars {
            if units == range.location { start = byte }
            if units == NSMaxRange(range) { return start..<byte }
            guard byte < bytes.count else { throw Issue.unreadable }
            let first = bytes[byte]
            let second = byte + 1 < bytes.count ? bytes[byte + 1] : 0
            // 苹果的 GB18030 还接受单字节 0x80。不能靠把前缀重新编码来找位置。
            byte += first <= 0x80 ? 1 : (0x30...0x39).contains(second) ? 4 : 2
            units += scalar.value > 0xFFFF ? 2 : 1
        }
        guard units == NSMaxRange(range), byte == bytes.count else { throw Issue.unreadable }
        return (range.location == units ? byte : start)..<byte
    }

    private static func decode(_ bytes: Data, format: Format) -> String? {
        let bom = format.bom
        guard (!format.hasBOM || !bom.isEmpty), bytes.starts(with: bom) else { return nil }
        let body = bytes.dropFirst(bom.count)
        // Foundation 读 UTF-8 时会额外吞一个 FEFF，即便已经把真正的 BOM 剥掉了。
        if format.encoding == .utf8 { return String(validating: body, as: UTF8.self) }
        if format.encoding == .utf16LittleEndian || format.encoding == .utf16BigEndian {
            guard body.count.isMultiple(of: 2) else { return nil }
        }
        if format.encoding == TextEncodingSniffer.gb18030, body.starts(with: [0x84, 0x31, 0x95, 0x33]) {
            return String(data: Data([0x61]) + body, encoding: format.encoding).map { String($0.dropFirst()) }
        }
        return String(data: body, encoding: format.encoding)
    }
}
