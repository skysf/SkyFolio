import Foundation
import SkyOPC
import SkyRichText

/// 文本框里的一段话，摊平成一格一格来改，和 Word 那边（WordParagraph）一个思路。DrawingML 简单得多：
/// 一段里只有字（`a:r`）、换行（`a:br`）、域（`a:fld`，页码日期，整体算一个字）和看不懂的东西（公式，也算一个字）。
struct SlideParagraph {
    struct Item {
        enum Kind { case text, lineBreak, object }
        var kind: Kind
        var text: String
        /// 字的格式（`a:rPr`）。
        var look: MarkupElement?
        /// 没动过的就是原来那个元素。
        var origin: MarkupElement?

        var length: Int { text.utf16.count }
    }

    static let object = "\u{FFFC}"

    let element: MarkupElement
    private let names: SlideNames
    private(set) var items: [Item]
    var properties: MarkupElement? { element.find("pPr") }
    /// 段落标记的格式：空段落接着打字用它。
    private(set) var end: MarkupElement?

    init(_ element: MarkupElement, names: SlideNames) {
        self.element = element
        self.names = names
        end = element.find("endParaRPr")
        items = element.elements.compactMap { child in
            guard child.namespace == .drawing else { return Item(kind: .object, text: Self.object, origin: child) }
            switch child.local {
            case "r": return Item(kind: .text, text: child.find("t")?.text ?? "", look: child.find("rPr"), origin: child)
            case "br": return Item(kind: .lineBreak, text: "\n", look: child.find("rPr"), origin: child)
            case "fld": return Item(kind: .object, text: Self.object, look: child.find("rPr"), origin: child)
            case "pPr", "endParaRPr": return nil
            default: return Item(kind: .object, text: Self.object, origin: child)
            }
        }
    }

    var text: String { items.reduce(into: "") { $0 += $1.text } }
    var length: Int { items.reduce(0) { $0 + $1.length } }

    // MARK: - 拼回去

    func rebuilt(properties: MarkupElement?? = nil) -> MarkupElement {
        element.with(children: children(properties ?? self.properties))
    }

    func rebuiltAsNew(properties: MarkupElement?) -> MarkupElement { MarkupElement(names.drawing + "p", .drawing, [], children(properties)) }

    private func children(_ properties: MarkupElement?) -> [MarkupNode] {
        var result: [MarkupNode] = properties.map { [.element($0)] } ?? []
        for item in joined() {
            if let origin = item.origin { result.append(.element(origin)); continue }
            let look = item.look.map { [$0] } ?? []
            switch item.kind {
            case .text: result.append(.element(names.a("r", [], look + [MarkupElement(names.drawing + "t", .drawing, [], [.text(item.text)])])))
            case .lineBreak: result.append(.element(names.a("br", [], look)))
            case .object: break
            }
        }
        if let end { result.append(.element(end)) }
        return result
    }

    /// 挨着的两段字，格式一样、至少有一段是改出来的，并成一段。空的不留。
    private func joined() -> [Item] {
        var result: [Item] = []
        for item in items where !(item.kind == .text && item.text.isEmpty && item.origin == nil) {
            if item.kind == .text, let last = result.last, last.kind == .text, item.origin == nil || last.origin == nil, last.look?.xml == item.look?.xml {
                result[result.count - 1].text += item.text
                result[result.count - 1].origin = nil
            } else {
                result.append(item)
            }
        }
        return result
    }

    // MARK: - 改

    /// 让 `offset` 落在两格中间。落在一个字中间就退到这个字前面。返回格子的下标和实际位置。
    private mutating func cut(at offset: Int) -> (index: Int, offset: Int) {
        var start = 0
        for (index, item) in items.enumerated() {
            let end = start + item.length
            if offset <= start { return (index, start) }
            guard offset < end else { start = end; continue }
            guard item.kind == .text else { return (index, start) }
            let units = Array(item.text.utf16)
            var split = offset - start
            if UTF16.isTrailSurrogate(units[split]) { split -= 1 }
            guard split > 0 else { return (index, start) }
            var first = item, second = item
            first.text = String(decoding: units[..<split], as: UTF16.self)
            second.text = String(decoding: units[split...], as: UTF16.self)
            (first.origin, second.origin) = (nil, nil)
            items.replaceSubrange(index...index, with: [first, second])
            return (index + 1, start + split)
        }
        return (items.count, start)
    }

    mutating func delete(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        // 只删到半个字（表情符号是两截）的，整个删掉。
        let units = Array(text.utf16)
        func isInside(_ offset: Int) -> Bool { units.indices.contains(offset) && UTF16.isTrailSurrogate(units[offset]) }
        let lower = cut(at: range.lowerBound).index
        let upper = cut(at: isInside(range.upperBound) ? range.upperBound + 1 : range.upperBound).index
        guard lower < upper else { return }
        // 删光了，段落标记接着用原来的格式，再打字不会变样。
        if lower == 0, upper == items.count, let look = items.first(where: { $0.look != nil })?.look { end = renamed(look, "endParaRPr") }
        items.removeSubrange(lower..<upper)
    }

    private func renamed(_ look: MarkupElement, _ name: String) -> MarkupElement {
        MarkupElement(names.drawing + name, .drawing, look.attributes, look.children)
    }

    /// 接着左边的字写；左边是链接的末尾就不接着是链接。
    @discardableResult
    mutating func insert(_ string: String, at offset: Int, look change: ((MarkupElement?) -> MarkupElement?)? = nil) -> Int {
        let string = RichText.cleaned(string)
        let (index, offset) = cut(at: offset)
        guard !string.isEmpty else { return offset }
        let own = look(before: index)
        let look = change.map { $0(own) } ?? own
        var new: [Item] = []
        for (position, line) in string.components(separatedBy: "\n").enumerated() {
            if position > 0 { new.append(Item(kind: .lineBreak, text: "\n", look: look)) }
            if !line.isEmpty { new.append(Item(kind: .text, text: line, look: look)) }
        }
        items.insert(contentsOf: new, at: index)
        return offset + string.utf16.count
    }

    /// 在第几格前面打字会是什么格式。
    private func look(before index: Int) -> MarkupElement? {
        let left = items[..<index].last { $0.kind != .object }, right = index < items.count ? items[index] : nil
        guard let source = left ?? items[index...].first(where: { $0.kind != .object }) else { return end.map { renamed($0, "rPr") } }
        guard let look = source.look, look.find("hlinkClick") != nil else { return source.look }
        if let right, right.look?.xml == look.xml, left != nil { return look }   // 在一个链接的中间
        return look.with(children: look.children.filter { $0.element?.local != "hlinkClick" })
    }

    func look(at offset: Int) -> MarkupElement? {
        var copy = self
        let index = copy.cut(at: offset).index
        return copy.look(before: index)
    }

    mutating func format(_ range: Range<Int>, _ change: (MarkupElement?) -> MarkupElement?) {
        let lower = cut(at: range.lowerBound).index
        let upper = cut(at: range.upperBound).index
        for index in lower..<max(lower, upper) where items[index].kind != .object {
            items[index].look = change(items[index].look)
            items[index].origin = nil
        }
        if items.isEmpty { end = change(end.map { renamed($0, "rPr") }).map { renamed($0, "endParaRPr") } }
    }

    func looks(in range: Range<Int>) -> [MarkupElement?] {
        var start = 0
        var result: [MarkupElement?] = []
        for item in items {
            let end = start + item.length
            if item.kind == .text, start < range.upperBound, end > range.lowerBound { result.append(item.look) }
            start = end
        }
        return result
    }

    func split(at offset: Int) -> (head: SlideParagraph, tail: SlideParagraph) {
        var head = self
        let index = head.cut(at: offset).index
        var tail = head
        // 光标后面没字了：新的一段接着用这里的格式。
        if index == head.items.count, let look = head.look(before: index) { tail.end = renamed(look, "endParaRPr") }
        tail.items = Array(head.items[index...])
        head.items = Array(head.items[..<index])
        if head.items.isEmpty, let look = tail.items.first?.look { head.end = renamed(look, "endParaRPr") }
        return (head, tail)
    }

    mutating func append(_ other: SlideParagraph) {
        items += other.items
        if items.isEmpty { end = other.end ?? end }
    }

    /// 加在最后，格式由外面定。
    mutating func append(_ string: String, look: MarkupElement?) {
        for (position, line) in RichText.cleaned(string).components(separatedBy: "\n").enumerated() {
            if position > 0 { items.append(Item(kind: .lineBreak, text: "\n", look: look)) }
            if !line.isEmpty { items.append(Item(kind: .text, text: line, look: look)) }
        }
    }

    /// 空着的时候接着打字用什么格式。
    mutating func setEnd(_ look: MarkupElement?) { end = look.map { renamed($0, "endParaRPr") } }
}
