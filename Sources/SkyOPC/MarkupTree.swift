import Foundation
import Synchronization

/// 一份 XML 部件的无损树，给「在 Word、PPT 里改一小块」用。
///
/// `XMLScanner` 只管读：前缀、注释、属性的写法和没听说过的元素都丢掉，读着方便，但写不回去。这里每个元素都记着自己在原文件里
/// 占哪一段字节：没动过的整段照抄，动过的只重写它自己的开始标签和变了的孩子。所以改一个字，这个部件里别的地方一个字节都不变，
/// 不认识的东西也丢不了（硬规矩第 3 条）。
///
/// 树是不可变的：改，就是从这个元素到根重新建一条路，别的枝杈接着用。撤销、版本、后台保存各拿一个根就行，不用拷贝整份文件。
public struct MarkupTree: Sendable {
    public enum Issue: Error, Equatable, Sendable {
        /// 第几个字节附近不对。
        case malformed(Int)
        /// 不是 UTF-8，或者带 DOCTYPE。Office 自己不会这样写；读得了，但不敢改。
        case unsupported
        case tooLarge
    }

    public var root: MarkupElement
    private let source: MarkupSource
    /// 根元素前面的声明、注释，和后面的空白。
    private let head: Range<Int>
    private let tail: Range<Int>

    public init(_ data: Data, maxElements: Int = 450_000, maxDepth: Int = 128) throws(Issue) {
        let source = MarkupSource(bytes: [UInt8](data))
        var parser = Parser(source: source, maxElements: maxElements, maxDepth: maxDepth)
        let (root, whole) = try parser.parse()
        self.root = root
        self.source = source
        head = 0..<whole.lowerBound
        tail = whole.upperBound..<source.bytes.count
    }

    /// 写回去的字节。一处没动过就和原来一模一样。
    public func data() -> Data {
        var output: [UInt8] = []
        output.reserveCapacity(source.bytes.count + 1024)
        output += source.bytes[head]
        root.write(into: &output)
        output += source.bytes[tail]
        return Data(output)
    }
}

/// 原文件的字节，整棵树共用一份。
final class MarkupSource: Sendable {
    let bytes: [UInt8]
    init(bytes: [UInt8]) { self.bytes = bytes }
}

public struct MarkupAttribute: Equatable, Sendable {
    /// 文件里的写法，带前缀（`w:val`）。
    public let name: String
    /// 去掉前缀的（`val`）。
    public let local: String
    public let namespace: OfficeNamespace
    public let value: String

    public init(_ name: String, _ value: String, namespace: OfficeNamespace = .none) {
        self.name = name
        local = XMLScanner.localName(name)
        self.namespace = namespace
        self.value = value
    }
}

public enum MarkupNode: Sendable {
    case element(MarkupElement)
    case text(MarkupText)
    /// 注释、处理指令：不解释，照抄。
    case verbatim(MarkupSpan)

    public var element: MarkupElement? {
        if case .element(let element) = self { element } else { nil }
    }

    public static func text(_ value: String) -> MarkupNode { .text(MarkupText(value: value, span: nil)) }
}

public struct MarkupSpan: Sendable {
    let source: MarkupSource
    let range: Range<Int>
}

public struct MarkupText: Sendable {
    public let value: String
    let span: MarkupSpan?
}

public final class MarkupElement: Sendable {
    private static let counter = Atomic<Int>(1)

    /// 这个元素的身份：改了内容还是它，整个程序里不重复。界面上的段落、AI 看到的块编号都靠它对上。
    public let id: Int
    public let name: String
    public let local: String
    public let namespace: OfficeNamespace
    public let attributes: [MarkupAttribute]
    public let children: [MarkupNode]
    private let source: MarkupSource?
    /// 整个没动过时，从 `<` 到最后的 `>`。
    private let whole: Range<Int>?
    /// 开始标签（连 `<`、`>`）。只动了里面时它照抄。
    private let opening: Range<Int>?

    fileprivate init(id: Int?, name: String, local: String, namespace: OfficeNamespace, attributes: [MarkupAttribute], children: [MarkupNode],
                     source: MarkupSource?, whole: Range<Int>?, opening: Range<Int>?) {
        self.id = id ?? Self.counter.wrappingAdd(1, ordering: .relaxed).newValue
        self.name = name
        self.local = local
        self.namespace = namespace
        self.attributes = attributes
        self.children = children
        self.source = source
        self.whole = whole
        self.opening = opening
    }

    /// 新做一个。`name` 带前缀，前缀得是这份文件里已经声明过的。
    public convenience init(_ name: String, _ namespace: OfficeNamespace, _ attributes: [MarkupAttribute] = [], _ children: [MarkupNode] = []) {
        self.init(id: nil, name: name, local: XMLScanner.localName(name), namespace: namespace, attributes: attributes, children: children,
                  source: nil, whole: nil, opening: nil)
    }

    public var elements: [MarkupElement] { children.compactMap(\.element) }

    /// 直接包含的文字。
    public var text: String {
        if children.count == 1, case .text(let text) = children[0] { return text.value }
        return children.reduce(into: "") { if case .text(let text) = $1 { $0 += text.value } }
    }

    public func child(_ local: String) -> MarkupElement? {
        for case .element(let element) in children where element.local == local && element.namespace == namespace { return element }
        return nil
    }

    /// 自己这套词汇里的属性：和元素同一个命名空间的（Word 的 `w:val`），或者没有前缀的（绘图、PPT 的 `val`）。
    public subscript(_ local: String) -> String? {
        attributes.first { $0.local == local && ($0.namespace == namespace || $0.namespace == .none) }?.value
    }

    public func attribute(_ local: String, _ namespace: OfficeNamespace) -> String? {
        attributes.first { $0.local == local && $0.namespace == namespace }?.value
    }

    // MARK: - 改出新的一个

    public func with(children new: [MarkupNode]) -> MarkupElement {
        if Self.isSame(children, new) { return self }
        return MarkupElement(id: id, name: name, local: local, namespace: namespace, attributes: attributes, children: new,
                          source: source, whole: nil, opening: opening)
    }

    public func with(attributes new: [MarkupAttribute]) -> MarkupElement {
        if new == attributes { return self }
        return MarkupElement(id: id, name: name, local: local, namespace: namespace, attributes: new, children: children,
                          source: source, whole: nil, opening: nil)
    }

    /// 换掉（或去掉）一个属性，别的照旧。
    public func setting(_ attribute: MarkupAttribute) -> MarkupElement {
        var attributes = attributes
        if let index = attributes.firstIndex(where: { $0.name == attribute.name }) { attributes[index] = attribute }
        else { attributes.append(attribute) }
        return with(attributes: attributes)
    }

    /// 内容照旧，换一个身份：拆成两段、复制一行时，新的那个不能和原来的重号。
    public func renewed() -> MarkupElement {
        MarkupElement(id: nil, name: name, local: local, namespace: namespace, attributes: attributes, children: children,
                   source: source, whole: whole, opening: opening)
    }

    /// 连里面的每一个都换身份：复制一整页、一个形状。
    public func copied() -> MarkupElement {
        let children = children.map { node in node.element.map { MarkupNode.element($0.copied()) } ?? node }
        return MarkupElement(id: nil, name: name, local: local, namespace: namespace, attributes: attributes, children: children,
                             source: source, whole: whole, opening: opening)
    }

    /// 文件里写的整数，夹在说得过去的范围里：坏文件里有接近整数上限的，一加就崩。
    public func integer(_ name: String, _ range: ClosedRange<Int> = -1_000_000...1_000_000) -> Int? {
        self[name].flatMap(Int.init).map { min(range.upperBound, max(range.lowerBound, $0)) }
    }

    /// 换掉、加上或者去掉一个属性子元素（`new` 是 nil 就去掉）。Office 要求它们按固定的先后排：放错了位置，
    /// 有的它不认，有的整份文件都打不开。`order` 里没有的（新版的扩展）留在后面。`space` 是子元素的命名空间，不给就和自己一样。
    public func replacingProperty(_ name: String, with new: MarkupElement?, order: [String], in space: OfficeNamespace? = nil) -> MarkupElement {
        let space = space ?? namespace
        var children = children
        if let index = children.firstIndex(where: { $0.element.map { $0.local == name && $0.namespace == space } == true }) {
            if let new { children[index] = .element(new) } else { children.remove(at: index) }
            return with(children: children)
        }
        guard let new else { return self }
        let rank = order.firstIndex(of: name) ?? order.count
        let position = children.firstIndex { node in
            guard let element = node.element else { return false }
            return (element.namespace == space ? order.firstIndex(of: element.local) ?? order.count : order.count) > rank
        }
        children.insert(.element(new), at: position ?? children.count)
        return with(children: children)
    }

    /// 把里面编号是 `id` 的那个换成 `nodes`（空的就是删掉）。没找到返回 nil。
    /// `descend` 挡住不用进去找的：找一段话不必翻遍每个字的格式。
    public func replacing(_ id: Int, with nodes: [MarkupNode], descend: (MarkupElement) -> Bool = { _ in true }) -> MarkupElement? {
        for (index, node) in children.enumerated() {
            guard case .element(let element) = node else { continue }
            if element.id == id {
                var children = children
                children.replaceSubrange(index...index, with: nodes)
                return with(children: children)
            }
            guard descend(element), let changed = element.replacing(id, with: nodes, descend: descend) else { continue }
            var children = children
            children[index] = .element(changed)
            return with(children: children)
        }
        return nil
    }

    /// 从自己往下到那一个，一路经过哪些（第一个是自己，最后一个是它）。
    public func path(to id: Int, descend: (MarkupElement) -> Bool = { _ in true }) -> [MarkupElement]? {
        if self.id == id { return [self] }
        for case .element(let element) in children where element.id == id || descend(element) {
            if let rest = element.path(to: id, descend: descend) { return [self] + rest }
        }
        return nil
    }

    /// 两份孩子是不是同样的那几个（不比内容，比是不是同一个对象）。
    private static func isSame(_ old: [MarkupNode], _ new: [MarkupNode]) -> Bool {
        guard old.count == new.count else { return false }
        return zip(old, new).allSatisfy { pair in
            switch pair {
            case (.element(let a), .element(let b)): a === b
            case (.text(let a), .text(let b)): a.span?.range == b.span?.range && a.span?.source === b.span?.source && a.value == b.value
            case (.verbatim(let a), .verbatim(let b)): a.range == b.range && a.source === b.source
            default: false
            }
        }
    }

    /// 是不是文件里原来的样子（一处没动过）。
    public var isOriginal: Bool { whole != nil }

    // MARK: - 写

    fileprivate func write(into output: inout [UInt8]) {
        if let whole, let source {
            output += source.bytes[whole]
            return
        }
        if let opening, let source {
            let bytes = source.bytes[opening]
            let selfClosed = bytes.count >= 2 && bytes[bytes.endIndex - 2] == UInt8(ascii: "/")
            if selfClosed {
                guard !children.isEmpty else { output += bytes; return }
                output += bytes.dropLast(2)
                output.append(UInt8(ascii: ">"))
            } else {
                output += bytes
            }
        } else {
            output.append(UInt8(ascii: "<"))
            output += name.utf8
            for attribute in attributes {
                output.append(UInt8(ascii: " "))
                output += attribute.name.utf8
                output += "=\"".utf8
                MarkupEscaping.append(attribute.value, inAttribute: true, to: &output)
                output.append(UInt8(ascii: "\""))
            }
            guard !children.isEmpty else { output += "/>".utf8; return }
            output.append(UInt8(ascii: ">"))
        }
        for child in children {
            switch child {
            case .element(let element): element.write(into: &output)
            case .verbatim(let span): output += span.source.bytes[span.range]
            case .text(let text):
                if let span = text.span { output += span.source.bytes[span.range] }
                else { MarkupEscaping.append(text.value, inAttribute: false, to: &output) }
            }
        }
        output += "</".utf8
        output += name.utf8
        output.append(UInt8(ascii: ">"))
    }

    /// 单独写出这一个元素（自检、比较两段格式是不是一样用）。
    public var xml: String {
        var output: [UInt8] = []
        write(into: &output)
        return String(decoding: output, as: UTF8.self)
    }
}

public enum MarkupEscaping {
    /// XML 1.0 里不许出现的字符（除了制表、换行、回车以外的控制字符）。粘贴、AI 给的文字里可能带着，写进文件 Word 就打不开了。
    public static func allows(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
        default: false
        }
    }

    public static func append(_ text: String, inAttribute: Bool, to output: inout [UInt8]) {
        for scalar in text.unicodeScalars where allows(scalar) {
            switch scalar {
            case "&": output += "&amp;".utf8
            case "<": output += "&lt;".utf8
            case ">": output += "&gt;".utf8
            case "\r": output += "&#13;".utf8
            case "\"" where inAttribute: output += "&quot;".utf8
            case "\n" where inAttribute: output += "&#10;".utf8
            case "\t" where inAttribute: output += "&#9;".utf8
            default: output += UTF8.encode(scalar)!
            }
        }
    }
}

/// Office 文件里用得到的命名空间。过渡版和严格版的网址不同、意思一样，合成一个。
public enum OfficeNamespace: Sendable, Equatable {
    case none, word, presentation, drawing, wordDrawing, picture, chart, diagram, wordShape, math, relationships, compatibility, vml, office
    case other

    public init(_ uri: String) {
        switch uri {
        case "": self = .none
        case "http://schemas.openxmlformats.org/wordprocessingml/2006/main", "http://purl.oclc.org/ooxml/wordprocessingml/main": self = .word
        case "http://schemas.openxmlformats.org/presentationml/2006/main", "http://purl.oclc.org/ooxml/presentationml/main": self = .presentation
        case "http://schemas.openxmlformats.org/drawingml/2006/main", "http://purl.oclc.org/ooxml/drawingml/main": self = .drawing
        case "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing", "http://purl.oclc.org/ooxml/drawingml/wordprocessingDrawing":
            self = .wordDrawing
        case "http://schemas.openxmlformats.org/drawingml/2006/picture", "http://purl.oclc.org/ooxml/drawingml/picture": self = .picture
        case "http://schemas.openxmlformats.org/drawingml/2006/chart", "http://purl.oclc.org/ooxml/drawingml/chart": self = .chart
        case "http://schemas.openxmlformats.org/drawingml/2006/diagram", "http://purl.oclc.org/ooxml/drawingml/diagram": self = .diagram
        case "http://schemas.microsoft.com/office/word/2010/wordprocessingShape": self = .wordShape
        case "http://schemas.openxmlformats.org/officeDocument/2006/math", "http://purl.oclc.org/ooxml/officeDocument/math": self = .math
        case "http://schemas.openxmlformats.org/officeDocument/2006/relationships", "http://purl.oclc.org/ooxml/officeDocument/relationships":
            self = .relationships
        case "http://schemas.openxmlformats.org/markup-compatibility/2006": self = .compatibility
        case "urn:schemas-microsoft-com:vml": self = .vml
        case "urn:schemas-microsoft-com:office:office": self = .office
        default: self = .other
        }
    }
}

// MARK: - 读

private struct Parser {
    private struct Frame {
        let name: String
        let namespace: OfficeNamespace
        let attributes: [MarkupAttribute]
        let opening: Range<Int>
        /// 进来之前的前缀表：这个元素声明过新前缀才存。
        let outer: [String: OfficeNamespace]?
        var children: [MarkupNode] = []
    }

    private let source: MarkupSource
    private let bytes: [UInt8]
    private let maxElements: Int
    private let maxDepth: Int
    private var index = 0
    private var stack: [Frame] = []
    private var prefixes: [String: OfficeNamespace] = ["xml": .other]
    private var elements = 0
    private var root: (element: MarkupElement, whole: Range<Int>)?

    init(source: MarkupSource, maxElements: Int, maxDepth: Int) {
        self.source = source
        bytes = source.bytes
        self.maxElements = maxElements
        self.maxDepth = maxDepth
    }

    private func at(_ offset: Int) -> UInt8 { offset < bytes.count ? bytes[offset] : 0 }

    private func starts(_ text: StaticString, at offset: Int) -> Bool {
        text.withUTF8Buffer { wanted in
            offset + wanted.count <= bytes.count && wanted.indices.allSatisfy { bytes[offset + $0] == wanted[$0] }
        }
    }

    private func find(_ text: StaticString, from offset: Int) throws(MarkupTree.Issue) -> Int {
        var position = offset
        while position < bytes.count {
            if starts(text, at: position) { return position }
            position += 1
        }
        throw .malformed(offset)
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x09 || byte == 0x0D }

    mutating func parse() throws(MarkupTree.Issue) -> (MarkupElement, Range<Int>) {
        guard String(validating: bytes, as: UTF8.self) != nil else { throw .unsupported }
        if starts("\u{FEFF}", at: 0) { index = 3 }
        if starts("<?xml", at: index) {
            let end = try find("?>", from: index)
            let declaration = String(decoding: bytes[index..<end], as: UTF8.self).lowercased()
            if let mark = declaration.range(of: "encoding"), !declaration[mark.upperBound...].contains("utf-8") { throw .unsupported }
        }
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "<") { try markup() } else { try characters() }
        }
        guard stack.isEmpty, let root else { throw .malformed(index) }
        return root
    }

    private mutating func markup() throws(MarkupTree.Issue) {
        let start = index
        switch at(index + 1) {
        case UInt8(ascii: "?"):
            index = try find("?>", from: index) + 2
            append(.verbatim(MarkupSpan(source: source, range: start..<index)))
        case UInt8(ascii: "!"):
            if starts("<!--", at: index) {
                index = try find("-->", from: index + 4) + 3
                append(.verbatim(MarkupSpan(source: source, range: start..<index)))
            } else if starts("<![CDATA[", at: index), !stack.isEmpty {
                let end = try find("]]>", from: index + 9)
                let value = String(decoding: bytes[(index + 9)..<end], as: UTF8.self)
                index = end + 3
                append(.text(MarkupText(value: value, span: MarkupSpan(source: source, range: start..<index))))
            } else {
                throw .unsupported
            }
        case UInt8(ascii: "/"):
            index += 2
            let name = try name()
            skipSpace()
            guard at(index) == UInt8(ascii: ">"), let frame = stack.popLast(), frame.name == name else { throw .malformed(start) }
            index += 1
            close(frame, whole: frame.opening.lowerBound..<index)
        default:
            try startTag()
        }
    }

    private mutating func startTag() throws(MarkupTree.Issue) {
        let start = index
        index += 1
        let elementName = try name()
        var raw: [(name: String, value: String)] = []
        while true {
            skipSpace()
            let byte = at(index)
            if byte == UInt8(ascii: ">") || (byte == UInt8(ascii: "/") && at(index + 1) == UInt8(ascii: ">")) { break }
            let attributeName = try name()
            skipSpace()
            guard at(index) == UInt8(ascii: "=") else { throw .malformed(index) }
            index += 1
            skipSpace()
            let quote = at(index)
            guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { throw .malformed(index) }
            let from = index + 1
            index = from
            while index < bytes.count, bytes[index] != quote { index += 1 }
            guard index < bytes.count else { throw .malformed(from) }
            raw.append((attributeName, try decoded(from..<index, inAttribute: true)))
            index += 1
        }
        let selfClosed = bytes[index] == UInt8(ascii: "/")
        index += selfClosed ? 2 : 1

        var outer: [String: OfficeNamespace]?
        for (name, value) in raw where name == "xmlns" || name.hasPrefix("xmlns:") {
            if outer == nil { outer = prefixes }
            prefixes[name == "xmlns" ? "" : String(name.dropFirst(6))] = OfficeNamespace(value)
        }
        let attributes = raw.map { name, value in
            guard let colon = name.firstIndex(of: ":") else { return MarkupAttribute(name, value) }
            return MarkupAttribute(name, value, namespace: prefixes[String(name[..<colon])] ?? .other)
        }
        let prefix = elementName.firstIndex(of: ":").map { String(elementName[..<$0]) } ?? ""
        let frame = Frame(name: elementName, namespace: prefixes[prefix] ?? (prefix.isEmpty ? .none : .other), attributes: attributes,
                          opening: start..<index, outer: outer)
        elements += 1
        guard elements <= maxElements, stack.count < maxDepth else { throw .tooLarge }
        if selfClosed { close(frame, whole: start..<index) } else { stack.append(frame) }
    }

    private mutating func close(_ frame: Frame, whole: Range<Int>) {
        if let outer = frame.outer { prefixes = outer }
        let element = MarkupElement(id: nil, name: frame.name, local: XMLScanner.localName(frame.name), namespace: frame.namespace,
                                 attributes: frame.attributes, children: frame.children, source: source, whole: whole, opening: frame.opening)
        if stack.isEmpty, root == nil { root = (element, whole) } else { append(.element(element)) }
    }

    private mutating func characters() throws(MarkupTree.Issue) {
        let start = index
        while index < bytes.count, bytes[index] != UInt8(ascii: "<") { index += 1 }
        if stack.isEmpty {
            guard bytes[start..<index].allSatisfy(Self.isSpace) else { throw .malformed(start) }
            return
        }
        append(.text(MarkupText(value: try decoded(start..<index, inAttribute: false), span: MarkupSpan(source: source, range: start..<index))))
    }

    /// 根元素外面的注释、声明不进树：它们整段算在开头、结尾里照抄。
    private mutating func append(_ node: MarkupNode) {
        guard !stack.isEmpty else { return }
        stack[stack.count - 1].children.append(node)
    }

    private mutating func skipSpace() {
        while index < bytes.count, Self.isSpace(bytes[index]) { index += 1 }
    }

    private mutating func name() throws(MarkupTree.Issue) -> String {
        let start = index
        while index < bytes.count {
            let byte = bytes[index]
            if Self.isSpace(byte) || byte == UInt8(ascii: ">") || byte == UInt8(ascii: "/") || byte == UInt8(ascii: "=") || byte == UInt8(ascii: "<") { break }
            index += 1
        }
        guard index > start else { throw .malformed(start) }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private func decoded(_ range: Range<Int>, inAttribute: Bool) throws(MarkupTree.Issue) -> String {
        let slice = bytes[range]
        let isPlain = !slice.contains { byte in
            byte == UInt8(ascii: "&") || byte == 0x0D || (inAttribute && (byte == 0x0A || byte == 0x09 || byte == UInt8(ascii: "<")))
        }
        if isPlain { return String(decoding: slice, as: UTF8.self) }
        var output: [UInt8] = []
        output.reserveCapacity(slice.count)
        var position = range.lowerBound
        while position < range.upperBound {
            let byte = bytes[position]
            switch byte {
            case UInt8(ascii: "&"):
                guard let end = bytes[position..<range.upperBound].firstIndex(of: UInt8(ascii: ";")) else { throw .malformed(position) }
                let entity = String(decoding: bytes[(position + 1)..<end], as: UTF8.self)
                switch entity {
                case "amp": output.append(UInt8(ascii: "&"))
                case "lt": output.append(UInt8(ascii: "<"))
                case "gt": output.append(UInt8(ascii: ">"))
                case "quot": output.append(UInt8(ascii: "\""))
                case "apos": output.append(UInt8(ascii: "'"))
                default:
                    let code = entity.hasPrefix("#x") ? UInt32(entity.dropFirst(2), radix: 16) : entity.hasPrefix("#") ? UInt32(entity.dropFirst()) : nil
                    guard let scalar = code.flatMap(Unicode.Scalar.init) else { throw .malformed(position) }
                    output += UTF8.encode(scalar)!
                }
                position = end + 1
            case 0x0D:
                // 换行统一成 \n，和 XML 的规矩一样；写回去照抄原字节，不受影响。
                output.append(inAttribute ? 0x20 : 0x0A)
                position += position + 1 < range.upperBound && bytes[position + 1] == 0x0A ? 2 : 1
            case 0x0A where inAttribute, 0x09 where inAttribute:
                output.append(0x20)
                position += 1
            case UInt8(ascii: "<"): throw .malformed(position)
            default:
                output.append(byte)
                position += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}
