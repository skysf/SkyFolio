import Foundation
import MD4C
import SkyDocs
import SkyText

public struct MarkdownDocumentContent: Sendable {
    public let model: DocumentModel
    public let bodyHTML: String
    /// 预览用本篇文档的图片槽位，页面本身拿不到任何文件路径。
    public let images: [String: String]
    public let links: [String: String]
}

public enum MarkdownReader {
    public static let byteLimit = 4 * 1024 * 1024

    public static func read(_ data: Data) throws -> MarkdownDocumentContent {
        guard data.count <= byteLimit else { throw DocumentReadError.tooLarge }
        guard let original = try? OriginalText(data) else { throw DocumentReadError.unreadableText }
        return try read(original)
    }

    public static func read(_ original: OriginalText) throws -> MarkdownDocumentContent {
        guard original.bytes.count <= byteLimit else { throw DocumentReadError.tooLarge }
        let source = MarkdownSource(original.text)
        let state = MarkdownParse(source: source)
        var parser = MD_PARSER()
        parser.flags = UInt32(MD_FLAG_NOHTML | MD_FLAG_TABLES | MD_FLAG_TASKLISTS | MD_FLAG_STRIKETHROUGH
                              | MD_FLAG_PERMISSIVEURLAUTOLINKS | MD_FLAG_FOOTNOTES)
        parser.enter_block = { type, detail, user in context(user).enter(type, detail) }
        parser.leave_block = { _, _, user in context(user).leaveBlock() }
        parser.enter_span = { type, detail, user in context(user).enter(type, detail) }
        parser.leave_span = { _, _, user in context(user).leave() }
        parser.text = { type, bytes, size, user in context(user).text(type, bytes!, Int(size)) }

        let result = source.bytes.withUnsafeBufferPointer { buffer in
            guard let start = buffer.baseAddress, buffer.count > source.bodyStart else { return Int32(0) }
            state.base = UInt(bitPattern: start)
            // swift 的 UTF-8 数组只在闭包内固定地址，回调只记偏移。
            return start.withMemoryRebound(to: CChar.self, capacity: buffer.count) { pointer in
                md_parse(pointer + source.bodyStart, UInt32(buffer.count - source.bodyStart),
                         &parser, Unmanaged.passUnretained(state).toOpaque())
            }
        }
        guard result == 0 else { throw state.exceeded ? DocumentReadError.tooLarge : DocumentReadError.invalidMarkdown }
        return state.finish()
    }
}

private func context(_ user: UnsafeMutableRawPointer?) -> MarkdownParse {
    Unmanaged<MarkdownParse>.fromOpaque(user!).takeUnretainedValue()
}

struct MarkdownSource {
    let bytes: [UInt8]
    private let starts: [Int]
    let frontMatter: Int?
    var bodyStart: Int { frontMatter.map { starts[$0] } ?? 0 }

    init(_ text: String) {
        let bytes = Array(text.utf8)
        self.bytes = bytes
        var offsets = [0]
        for index in bytes.indices {
            if bytes[index] == 10 || (bytes[index] == 13 && (index + 1 == bytes.count || bytes[index + 1] != 10)) {
                offsets.append(index + 1)
            }
        }
        if offsets.last != bytes.count { offsets.append(bytes.count) }
        starts = offsets
        let first = Self.line(bytes, offsets, 1)
        frontMatter = first == "---" ? (2..<offsets.count).first {
            let marker = Self.line(bytes, offsets, $0)
            return marker == "---" || marker == "..."
        } : nil
    }

    func line(at offset: Int) -> Int {
        var low = 0, high = starts.count
        while low + 1 < high {
            let mid = (low + high) / 2
            if starts[mid] <= offset { low = mid } else { high = mid }
        }
        return low + 1
    }

    func text(_ lines: ClosedRange<Int>) -> String {
        let end = min(lines.upperBound, starts.count - 1)
        guard lines.lowerBound <= end else { return "" }
        return Self.line(bytes, starts, lines.lowerBound, through: end)
    }

    func line(_ number: Int) -> String { Self.line(bytes, starts, number) }

    private static func line(_ bytes: [UInt8], _ starts: [Int], _ number: Int, through last: Int? = nil) -> String {
        guard number > 0, (last ?? number) < starts.count else { return "" }
        let start = starts[number - 1]
        var end = starts[last ?? number]
        if end > start, bytes[end - 1] == 10 { end -= 1 }
        if end > start, bytes[end - 1] == 13 { end -= 1 }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }
}

enum MarkdownHTML {
    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }

    static func entity(_ bytes: UnsafePointer<CChar>, count: Int) -> String {
        let literal = String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self)
        if literal.hasPrefix("&#") {
            var value = literal.dropFirst(2).dropLast()
            let hex = value.first == "x" || value.first == "X"
            if hex { value = value.dropFirst() }
            return UInt32(value, radix: hex ? 16 : 10).flatMap { $0 == 0 ? nil : Unicode.Scalar($0) }.map(String.init) ?? "�"
        }
        guard let match = entity_lookup(bytes, count) else { return literal }
        let points = match.pointee.codepoints
        let first = Unicode.Scalar(points.0).map(String.init) ?? ""
        guard points.1 != 0, let second = Unicode.Scalar(points.1) else { return first }
        return first + String(second)
    }

    static func attribute(_ attribute: MD_ATTRIBUTE) -> String {
        guard let text = attribute.text, let offsets = attribute.substr_offsets, let types = attribute.substr_types else {
            return ""
        }
        var index = 0
        var result = ""
        while offsets[index] < attribute.size {
            let start = Int(offsets[index])
            let count = Int(offsets[index + 1]) - start
            switch types[index] {
            case MD_TEXT_ENTITY: result += entity(text + start, count: count)
            case MD_TEXT_NULLCHAR: result += "�"
            default: result += String(decoding: UnsafeRawBufferPointer(start: text + start, count: count), as: UTF8.self)
            }
            index += 1
        }
        return result
    }
}
