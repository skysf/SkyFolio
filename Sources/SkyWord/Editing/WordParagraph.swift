import Foundation
import SkyOPC

/// 一段话摊平成一小格一小格：同样格式的一段字、一张图、一个看不见的标记。改都在这一层上做，改完再按原来的层次拼回去。
///
/// 界面上看到的字就是各格 `text` 连起来：图片、脚注号这些整体算一格，占一个字（U+FFFC）；书签、批注的边界、域代码、
/// 已经删掉的修订占零个字，但一直在原来的位置上，改旁边的字不会碰掉它们。
struct WordParagraph {
    struct Item {
        enum Kind { case text, object, marker }
        /// 从段落往下套着的几层：超链接、别人插入的修订……最里面一层通常是 run。
        var chain: [MarkupElement]
        var node: MarkupNode
        var text: String
        var kind: Kind

        var length: Int { text.utf16.count }
        var run: MarkupElement? { chain.last.flatMap { $0.isRun ? $0 : nil } }
        var element: MarkupElement? { node.element }
    }

    /// 一个完整的域（页码、目录、交叉引用）从第几格到第几格。
    private struct Field { let begin: Int, separate: Int?, end: Int }

    static let object = "\u{FFFC}"

    let element: MarkupElement
    private let names: WordNames
    private(set) var items: [Item]

    init(_ element: MarkupElement, names: WordNames) {
        self.element = element
        self.names = names
        items = Self.items(of: element)
    }

    var text: String { items.reduce(into: "") { $0 += $1.text } }
    var length: Int { items.reduce(0) { $0 + $1.length } }
    var properties: MarkupElement? { element.child("pPr") }

    // MARK: - 摊平

    private static let properties: Set<String> = ["pPr", "rPr", "sdtPr", "sdtEndPr", "smartTagPr", "customXmlPr", "fldData"]
    private static let containers: Set<String> = ["r", "hyperlink", "ins", "moveTo", "smartTag", "sdt", "sdtContent", "customXml", "fldSimple", "dir", "bdo"]
    private static let objects: Set<String> = ["drawing", "pict", "object", "sym", "footnoteReference", "endnoteReference", "footnoteRef",
                                               "endnoteRef", "ruby", "contentPart", "pgNum"]

    private static func isProperty(_ element: MarkupElement) -> Bool { element.namespace == .word && properties.contains(element.local) }

    static func items(of paragraph: MarkupElement) -> [Item] {
        var items: [Item] = []
        // 每层域走到哪了：代码那半截（begin 到 separate）不显示。
        var fields: [Bool] = []
        func visit(_ parent: MarkupElement, chain: [MarkupElement]) {
            for node in parent.children {
                guard case .element(let element) = node else {
                    // 排版用的空白不要；注释这些照样留着。
                    if case .text(let text) = node, text.value.allSatisfy(\.isWhitespace) { continue }
                    items.append(Item(chain: chain, node: node, text: "", kind: .marker))
                    continue
                }
                if isProperty(element) { continue }
                if element.namespace == .word, containers.contains(element.local), !isFixed(element) {
                    visit(element, chain: chain + [element])
                    continue
                }
                if element.namespace == .word, element.local == "fldChar" {
                    switch element["fldCharType"] {
                    case "begin": fields.append(true)
                    case "separate": if !fields.isEmpty { fields[fields.count - 1] = false }
                    case "end": _ = fields.popLast()
                    default: break
                    }
                }
                let hidden = fields.contains(true) || chain.last?.child("rPr")?.toggle("vanish") == true
                let (text, kind) = hidden ? ("", .marker) : shown(element)
                items.append(Item(chain: chain, node: node, text: text, kind: kind))
            }
        }
        visit(paragraph, chain: [])
        return items
    }

    /// 锁着内容的控件整个当一个图：看得见，动不了里面。
    static func isFixed(_ element: MarkupElement) -> Bool {
        guard element.local == "sdt", let lock = element.child("sdtPr")?.child("lock")?["val"] else { return false }
        return lock == "contentLocked" || lock == "sdtContentLocked"
    }

    /// 不许删的控件（和「不许改里面」是两回事）。
    static func isKept(_ element: MarkupElement) -> Bool {
        guard element.namespace == .word, element.local == "sdt", let lock = element.child("sdtPr")?.child("lock")?["val"] else { return false }
        return lock == "sdtLocked" || lock == "sdtContentLocked"
    }

    /// 删掉这几个字，会不会连不许删的控件一起删了。
    func removesKept(_ range: Range<Int>) -> Bool {
        let starts = starts
        func isInside(_ index: Int) -> Bool { items[index].length > 0 && starts[index] >= range.lowerBound && starts[index] + items[index].length <= range.upperBound }
        for index in items.indices where isInside(index) {
            if let element = items[index].element, Self.isKept(element) { return true }
            for control in items[index].chain where Self.isKept(control) {
                // 控件里的字一个不剩，控件也就没了。
                let own = items.indices.filter { items[$0].length > 0 && items[$0].chain.contains { $0 === control } }
                if own.allSatisfy(isInside) { return true }
            }
        }
        return false
    }

    private static func shown(_ element: MarkupElement) -> (String, Item.Kind) {
        switch element.namespace {
        case .word:
            switch element.local {
            case "t": return element.text.isEmpty ? ("", .marker) : (element.text, .text)
            case "tab", "ptab": return ("\t", .text)
            case "cr": return ("\n", .text)
            case "br": return element["type"] == nil || element["type"] == "textWrapping" ? ("\n", .text) : (object, .object)
            case "noBreakHyphen": return ("\u{2011}", .text)
            case "softHyphen": return ("\u{AD}", .text)
            case "sdt": return (object, .object)
            default: return objects.contains(element.local) ? (object, .object) : ("", .marker)
            }
        case .math, .compatibility: return (object, .object)
        default: return ("", .marker)
        }
    }

    // MARK: - 拼回去

    /// 按现在的几格重新拼成一段。没动过的那几层还是原来的对象，写回去照抄原字节。
    func rebuilt(properties: MarkupElement?? = nil) -> MarkupElement {
        let kept: [MarkupNode] = switch properties {
        case nil: element.children.filter { $0.element.map(Self.isProperty) == true }
        case .some(let new): new.map { [.element($0)] } ?? []
        }
        return element.with(children: kept + grouped(items[...], depth: 0))
    }

    /// 拼成新的一段：换一个身份，也不带原来的段落编号（Word 要求每段的 paraId 不重复）。
    func rebuiltAsNew(properties: MarkupElement?) -> MarkupElement {
        names.make("p", [], (properties.map { [.element($0)] } ?? []) + grouped(items[...], depth: 0))
    }

    private func grouped(_ items: ArraySlice<Item>, depth: Int) -> [MarkupNode] {
        var result: [MarkupNode] = []
        var index = items.startIndex
        while index < items.endIndex {
            guard items[index].chain.count > depth else {
                result.append(items[index].node)
                index += 1
                continue
            }
            let container = items[index].chain[depth]
            var end = index + 1
            while end < items.endIndex, items[end].chain.count > depth, items[end].chain[depth] === container { end += 1 }
            var inner = grouped(items[index..<end], depth: depth + 1)
            if container.isRun { inner = joinedText(inner) }
            var rebuilt = container.with(children: container.children.filter { $0.element.map(Self.isProperty) == true } + inner)
            if rebuilt !== container { rebuilt = Self.unbound(rebuilt) }
            result.append(.element(rebuilt))
            index = end
        }
        return joinedRuns(result)
    }

    /// 内容控件里的字改过了：不再是「点这里输入」的提示，也不再跟着文档属性走——留着绑定，Word 一打开就拿旧值盖回来。
    private static func unbound(_ element: MarkupElement) -> MarkupElement {
        guard element.local == "sdt", let properties = element.child("sdtPr") else { return element }
        let kept = properties.children.filter { $0.element.map { ["showingPlcHdr", "dataBinding"].contains($0.local) } != true }
        let new = properties.with(children: kept)
        return element.with(children: element.children.map { $0.element === properties ? .element(new) : $0 })
    }

    /// 一个 run 里挨着的两段字，只要有一段是新的就并成一段。
    private func joinedText(_ nodes: [MarkupNode]) -> [MarkupNode] {
        func isText(_ node: MarkupNode) -> MarkupElement? { node.element.flatMap { $0.namespace == .word && $0.local == "t" ? $0 : nil } }
        var result: [MarkupNode] = []
        for node in nodes {
            if let next = isText(node), let last = result.last.flatMap(isText), !next.isOriginal || !last.isOriginal {
                result[result.count - 1] = .element(names.text(last.text + next.text))
            } else {
                result.append(node)
            }
        }
        return result
    }

    /// 格式一样、挨着、至少有一个是改出来的两个 run 并成一个：来回加粗取消几次，文件里不会越切越碎。
    private func joinedRuns(_ nodes: [MarkupNode]) -> [MarkupNode] {
        func isPlain(_ run: MarkupElement) -> Bool {
            run.isRun && run.elements.allSatisfy { $0.namespace == .word && ["rPr", "t", "tab", "br", "cr", "noBreakHyphen", "softHyphen"].contains($0.local) }
        }
        var result: [MarkupNode] = []
        for node in nodes {
            if let next = node.element, isPlain(next), let last = result.last?.element, isPlain(last),
               !next.isOriginal || !last.isOriginal, last.child("rPr")?.xml == next.child("rPr")?.xml {
                let content = last.children + next.children.filter { $0.element.map(Self.isProperty) != true }
                result[result.count - 1] = .element(last.with(children: joinedText(content)))
            } else {
                result.append(node)
            }
        }
        return result
    }

    // MARK: - 位置

    /// 每格从第几个字开始。
    private var starts: [Int] {
        var offset = 0
        return items.map { item in
            defer { offset += item.length }
            return offset
        }
    }

    /// 让 `offset` 落在两格中间，必要时把一段字切开。落在一个字中间（代理对）就退到这个字前面。返回实际的位置。
    private mutating func cut(at offset: Int) -> Int {
        var start = 0
        for (index, item) in items.enumerated() {
            let end = start + item.length
            guard offset > start, offset < end else { start = end; continue }
            guard item.kind == .text else { return start }
            var split = String.Index(utf16Offset: offset - start, in: item.text)
            split = item.text.unicodeScalars.index(split, offsetBy: 0)
            if String.Index(split, within: item.text.unicodeScalars) == nil {
                split = item.text.unicodeScalars.indices.last { $0 < split } ?? item.text.startIndex
            }
            let head = String(item.text[..<split]), tail = String(item.text[split...])
            guard !head.isEmpty, !tail.isEmpty else { return head.isEmpty ? start : end }
            var first = item, second = item
            (first.text, first.node) = (head, .element(names.text(head)))
            (second.text, second.node) = (tail, .element(names.text(tail)))
            items.replaceSubrange(index...index, with: [first, second])
            return start + first.length
        }
        return min(offset, start)
    }

    private var fields: [Field] {
        var open: [(begin: Int, separate: Int?)] = []
        var result: [Field] = []
        for (index, item) in items.enumerated() {
            guard let element = item.element, element.namespace == .word, element.local == "fldChar" else { continue }
            switch element["fldCharType"] {
            case "begin": open.append((index, nil))
            case "separate": if !open.isEmpty { open[open.count - 1].separate = index }
            case "end": if let last = open.popLast() { result.append(Field(begin: last.begin, separate: last.separate, end: index)) }
            default: break
            }
        }
        return result
    }

    // MARK: - 删

    /// 删掉一段看得见的字。标记都留着；一个域的结果整个删光了，域代码跟着走，不然 Word 一更新它又冒出来。
    mutating func delete(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        let lower = cut(at: range.lowerBound), upper = cut(at: range.upperBound)
        guard lower < upper else { return }
        let starts = starts
        var removed = Set(items.indices.filter { items[$0].length > 0 && starts[$0] >= lower && starts[$0] + items[$0].length <= upper })
        for field in fields {
            let shown = (field.begin...field.end).filter { items[$0].length > 0 }
            guard !shown.isEmpty, shown.allSatisfy(removed.contains) else { continue }
            removed.formUnion((field.begin...field.end).filter { !Self.isBoundary(items[$0]) })
        }
        items = items.indices.filter { !removed.contains($0) }.map { items[$0] }
    }

    /// 书签、批注、权限范围的边界：成对出现，另一半可能在别的段落里。
    static func isBoundary(_ item: Item) -> Bool {
        guard let element = item.element, element.namespace == .word else { return false }
        return element.local.hasSuffix("Start") || element.local.hasSuffix("End") || element.local == "commentReference"
    }

    // MARK: - 加

    /// 在 `offset` 插入文字，接着左边的格式写；`look` 是额外要改的格式（先按了 ⌘B 再打字）。返回插入后的位置。
    @discardableResult
    mutating func insert(_ string: String, at offset: Int, look: ((MarkupElement?) -> MarkupElement?)? = nil) -> Int {
        let string = Self.cleaned(string)
        let offset = cut(at: offset)
        guard !string.isEmpty else { return offset }
        var (index, chain) = home(at: offset)
        if let look, let run = chain.last {
            chain[chain.count - 1] = withProperties(run, look(run.child("rPr")))
        }
        let new = Self.pieces(string).map { piece -> Item in
            let node: MarkupElement = switch piece {
            case "\n": names.make("br")
            case "\t": names.make("tab")
            default: names.text(piece)
            }
            return Item(chain: chain, node: .element(node), text: piece, kind: .text)
        }
        items.insert(contentsOf: new, at: index)
        return offset + string.utf16.count
    }

    /// 插入一张图这样整体算一格的东西。
    mutating func insertObject(_ element: MarkupElement, at offset: Int) {
        let offset = cut(at: offset)
        var (index, chain) = home(at: offset)
        if let run = chain.last, run.isRun, !run.isOriginal || run.children.contains(where: { $0.element?.local != "rPr" }) {
            chain[chain.count - 1] = newRun(run.child("rPr"))   // 图自己占一个 run，不和两边的字混在一起
        }
        index = min(index, items.count)
        items.insert(Item(chain: chain, node: .element(element), text: Self.object, kind: .object), at: index)
    }

    /// 文件里不能有的控制字符去掉，各种换行统一成 \n。
    static func cleaned(_ string: String) -> String {
        var result = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in string.unicodeScalars {
            defer { previous = scalar }
            switch scalar {
            case "\n" where previous == "\r": continue
            case "\r", "\u{2028}", "\u{2029}", "\u{B}", "\u{C}", "\u{85}": result.append("\n")
            case "\u{FFFC}", "\u{FEFF}": continue
            default: if MarkupEscaping.allows(scalar) { result.append(scalar) }
            }
        }
        return String(result)
    }

    /// 换行和制表符单独成一格：它们在文件里是自己的元素。
    private static func pieces(_ string: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in string {
            if character == "\n" || character == "\t" {
                if !current.isEmpty { result.append(current) }
                result.append(String(character))
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// 插入的字放在第几格前面、套在哪几层里。
    ///
    /// 平常接着左边的字写。左边是超链接、别人插入的修订、自动更新的域的末尾时写到它外面：Word 也这样，
    /// 不然接着链接打的字全成了链接，接着页码打的字一更新就没了。
    private func home(at offset: Int) -> (index: Int, chain: [MarkupElement]) {
        let starts = starts
        let left = items.indices.last { items[$0].length > 0 && starts[$0] + items[$0].length == offset }
        let right = items.indices.first { items[$0].length > 0 && starts[$0] == offset }
        guard let left else {
            guard let right else { return (items.count, [newRun(properties?.child("rPr"))]) }
            let chain = items[right].chain
            if let depth = chain.firstIndex(where: Self.closesAtEdge) {
                var index = right
                while index > 0, items[index - 1].chain.count > depth, items[index - 1].chain[depth] === chain[depth] { index -= 1 }
                return (index, Array(chain[..<depth]) + [newRun(plainLook(near: right))])
            }
            if items[right].kind != .text { return (right, [newRun(plainLook(near: right))]) }
            if let field = fields.first(where: { $0.begin < right && right < $0.end }) {
                return (field.begin, [newRun(plainLook(near: right))])
            }
            return (right, chain)
        }
        let chain = items[left].chain
        for (depth, container) in chain.enumerated() where Self.closesAtEdge(container) {
            let continues = right.map { items[$0].chain.count > depth && items[$0].chain[depth] === container } ?? false
            guard !continues else { continue }
            let last = items.indices.last { items[$0].chain.count > depth && items[$0].chain[depth] === container } ?? left
            return (last + 1, Array(chain[..<depth]) + [newRun(plainLook(near: left))])
        }
        if let field = fields.first(where: { $0.begin < left && left < $0.end && !($0.begin < (right ?? .max) && (right ?? .max) < $0.end) }) {
            return (field.end + 1, Array(items[field.end].chain.dropLast()) + [newRun(plainLook(near: left))])
        }
        if items[left].kind == .object { return (left + 1, Array(chain.dropLast(items[left].run == nil ? 0 : 1)) + [newRun(plainLook(near: left))]) }
        return (left + 1, chain)
    }

    private static func closesAtEdge(_ element: MarkupElement) -> Bool {
        element.namespace == .word && ["hyperlink", "ins", "moveTo", "fldSimple"].contains(element.local)
    }

    /// 旁边那段普通文字的格式。图片、脚注号自己的格式（上标）和链接的样子（蓝字下划线）不能传给新打的字。
    private func plainLook(near index: Int) -> MarkupElement? {
        func isPlain(_ item: Item) -> Bool { item.kind == .text && !item.chain.contains { $0.local == "hyperlink" && $0.namespace == .word } }
        let near = items[..<index].last(where: isPlain) ?? items[index...].first(where: isPlain)
        if let near { return near.run?.child("rPr") }
        guard var look = items[index].run?.child("rPr") else { return nil }
        for name in ["rStyle", "vertAlign", "u", "color"] { look = look.replacingProperty(name, with: nil, order: WordOrder.run) }
        return look
    }

    /// 段落标记的格式里可能记着「这个段落标记是谁插入的」，不能抄到字上。
    private func newRun(_ look: MarkupElement?) -> MarkupElement { withProperties(names.make("r"), look?.withoutRevisions()) }

    private func withProperties(_ run: MarkupElement, _ look: MarkupElement?) -> MarkupElement {
        let rest = run.children.filter { $0.element.map { $0.local == "rPr" && $0.namespace == .word } != true }
        guard let look, !look.children.isEmpty else { return run.with(children: rest) }
        // 可能是从段落标记（pPr 里的 rPr）抄来的，名字一样，直接能用。
        return run.with(children: [.element(look)] + rest)
    }

    // MARK: - 格式

    /// 一段字换格式：`change` 收到原来的 rPr，还回新的。
    mutating func format(_ range: Range<Int>, _ change: (MarkupElement?) -> MarkupElement?) {
        let lower = cut(at: range.lowerBound), upper = cut(at: range.upperBound)
        guard lower < upper else { return }
        let starts = starts
        var changed: [ObjectIdentifier: MarkupElement] = [:]
        for index in items.indices where items[index].length > 0 && starts[index] >= lower && starts[index] + items[index].length <= upper {
            guard let run = items[index].run else { continue }
            // 同一个 run 里的几格换成同一个新的，拼回去还是一个。
            let new = changed[ObjectIdentifier(run)] ?? withProperties(run, change(run.child("rPr")))
            changed[ObjectIdentifier(run)] = new
            items[index].chain[items[index].chain.count - 1] = new
        }
    }

    /// 一段里每格字的格式（工具栏要知道选中的是不是粗体）。
    func looks(in range: Range<Int>) -> [MarkupElement?] {
        let starts = starts
        return items.indices.filter { items[$0].kind == .text && starts[$0] < range.upperBound && starts[$0] + items[$0].length > range.lowerBound }
            .map { items[$0].run?.child("rPr") }
    }

    /// 光标在这里打字会是什么格式。
    func look(at offset: Int) -> MarkupElement? {
        var copy = self
        let offset = copy.cut(at: offset)
        return copy.home(at: offset).chain.last?.child("rPr")
    }

    /// 选中的字套上（或去掉）一层容器：超链接。
    mutating func wrap(_ range: Range<Int>, in container: MarkupElement?, removing local: String) {
        let lower = cut(at: range.lowerBound), upper = cut(at: range.upperBound)
        guard lower < upper else { return }
        let starts = starts
        for index in items.indices where items[index].length > 0 && starts[index] >= lower && starts[index] + items[index].length <= upper {
            var chain = items[index].chain.filter { !($0.namespace == .word && $0.local == local) }
            if let container { chain.insert(container, at: max(0, chain.count - 1)) }
            items[index].chain = chain
        }
    }

    // MARK: - 拆开、接上

    /// 从 `offset` 拆成两半。边界标记各归各的：开始的跟着后面的字走，结束的留在前面。
    func split(at offset: Int) -> (head: WordParagraph, tail: WordParagraph) {
        var head = self
        let offset = head.cut(at: offset)
        let starts = head.starts
        var index = head.items.indices.first { head.items[$0].length > 0 && starts[$0] >= offset } ?? head.items.count
        while index > 0, index < head.items.count, head.items[index - 1].length == 0, Self.opens(head.items[index - 1]) { index -= 1 }
        var tail = head
        tail.items = Array(head.items[index...])
        head.items = Array(head.items[..<index])
        return (head, tail)
    }

    private static func opens(_ item: Item) -> Bool {
        guard let element = item.element, element.namespace == .word else { return false }
        if element.local == "fldChar" { return element["fldCharType"] != "end" }
        return element.local.hasSuffix("Start") || element.local == "instrText"
    }

    mutating func append(_ other: WordParagraph) { items += other.items }
    mutating func append(_ markers: [Item]) { items += markers }
    mutating func prepend(_ markers: [Item]) { items = markers + items }
    mutating func replaceItems(_ new: [Item]) { items = new }

    /// 只剩标记、没有字和图了。
    var isBlank: Bool { items.allSatisfy { $0.length == 0 } }

    /// 整段删掉时要留下来的：另一半在别处的边界标记，和没配上对的域的头或尾。丢了它们，别处的那一半就悬空了。
    static func orphans(in items: [Item]) -> [Item] {
        func key(_ element: MarkupElement) -> String? {
            for suffix in ["Start", "End"] where element.local.hasSuffix(suffix) { return element.local.dropLast(suffix.count) + "#" + (element["id"] ?? "") }
            return nil
        }
        var counts: [String: Int] = [:]
        for item in items { if let element = item.element, element.namespace == .word, let key = key(element) { counts[key, default: 0] += 1 } }
        var result = Set<Int>()
        var open: [[Int]] = []
        for (index, item) in items.enumerated() {
            guard let element = item.element, element.namespace == .word else { continue }
            if let key = key(element), counts[key] == 1 { result.insert(index) }
            switch (element.local, element["fldCharType"]) {
            case ("fldChar", "begin"): open.append([index])
            case ("fldChar", "end"): if open.popLast() == nil { result.insert(index) }
            case ("fldChar", _), ("instrText", _):
                if open.isEmpty { result.insert(index) } else { open[open.count - 1].append(index) }
            default: break
            }
        }
        for field in open { result.formUnion(field) }
        return items.indices.filter(result.contains).map { items[$0] }
    }
}
