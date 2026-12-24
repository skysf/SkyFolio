import Foundation
import SkyOPC

/// 文档里的一个位置：哪一段、这一段里第几个字（UTF-16，图片和脚注号各算一个字）。
public struct WordPoint: Hashable, Sendable {
    public var paragraph: Int
    public var offset: Int

    public init(paragraph: Int, offset: Int) {
        self.paragraph = paragraph
        self.offset = offset
    }
}

/// 选中的一段，`start` 在前。没选东西时两头一样，就是光标。
public struct WordSelection: Equatable, Sendable {
    public var start: WordPoint
    public var end: WordPoint

    public init(start: WordPoint, end: WordPoint) {
        self.start = start
        self.end = end
    }

    public init(at point: WordPoint) { self.init(start: point, end: point) }

    public var isCollapsed: Bool { start == end }
}

/// 对字做的一种格式改动。
public enum WordTextChange: Equatable, Sendable {
    case bold(Bool), italic(Bool), underline(Bool), strike(Bool), superscript(Bool), subscripted(Bool)
    /// 六位十六进制；nil 是自动。
    case color(String?)
    /// Word 的突出显示只有固定的十几种颜色，用它的名字（yellow……）；nil 是去掉。
    case highlight(String?)
    case size(Double)
    case font(String)
    /// 清除格式，回到样式定的样子。
    case plain
}

extension WordFile {
    // MARK: - 找

    func names(in part: String) -> WordNames? { trees[part].flatMap { WordNames($0.root) } }

    /// 能改的一段，连同它在哪。
    func editable(_ id: Int) throws -> (place: Place, content: WordParagraph) {
        if let lock { throw WordEditError.locked(lock) }
        guard let place = place(of: id), place.element.isParagraph, let names = names(in: place.part) else { throw WordEditError.missingParagraph }
        guard !place.path.contains(where: WordParagraph.isFixed) else { throw WordEditError.unsupportedPlace }
        return (place, WordParagraph(place.element, names: names))
    }

    /// 从上到下所有的段落，表格里的也在内。
    static func paragraphs(in element: MarkupElement) -> [MarkupElement] {
        if element.isParagraph { return [element] }
        guard isContainer(element) else { return [] }
        return element.elements.flatMap(paragraphs)
    }

    public func text(of paragraph: Int) -> String? {
        guard let place = place(of: paragraph), place.element.isParagraph, let names = names(in: place.part) else { return nil }
        return WordParagraph(place.element, names: names).text
    }

    /// 选中的部分落在每一段里的哪几个字。
    func spans(of selection: WordSelection) throws -> [(paragraph: MarkupElement, range: Range<Int>, part: String)] {
        guard let place = place(of: selection.start.paragraph), let root = trees[place.part]?.root, let names = names(in: place.part) else {
            throw WordEditError.missingParagraph
        }
        let all = selection.start.paragraph == selection.end.paragraph ? [place.element] : Self.paragraphs(in: root)
        guard let first = all.firstIndex(where: { $0.id == selection.start.paragraph }),
              let last = all.firstIndex(where: { $0.id == selection.end.paragraph }), first <= last else { throw WordEditError.missingParagraph }
        return all[first...last].enumerated().map { index, paragraph in
            let length = WordParagraph(paragraph, names: names).length
            let lower = index == 0 ? min(selection.start.offset, length) : 0
            let upper = first + index == last ? min(selection.end.offset, length) : length
            return (paragraph, lower..<max(lower, upper), place.part)
        }
    }

    /// 整个拿掉之前：里面有不许删的内容控件就整步不做。
    static func requireRemovable(_ element: MarkupElement) throws {
        if WordParagraph.isKept(element) { throw WordEditError.unsupportedPlace }
        for child in element.elements { try requireRemovable(child) }
    }

    private static func requireRemovable(_ content: WordParagraph, _ range: Range<Int>) throws {
        if content.removesKept(range) { throw WordEditError.unsupportedPlace }
    }

    private static func endsSection(_ paragraph: MarkupElement) -> Bool { paragraph.child("pPr")?.child("sectPr") != nil }

    /// 分节符存在段落的属性里：这一段的结尾也是一节的结尾。段落换了属性，它得留在原来的位置。
    private func properties(_ properties: MarkupElement?, carryingSectionOf other: MarkupElement?, names: WordNames) -> MarkupElement? {
        let section = other?.child("sectPr")
        guard properties?.child("sectPr") !== section else { return properties }
        return (properties ?? names.make("pPr")).replacingProperty("sectPr", with: section, order: WordOrder.paragraph)
    }

    // MARK: - 打字

    /// 选中的换成 `text`；没选就是在光标处插入。返回新的光标位置。
    @discardableResult
    public mutating func replaceText(in selection: WordSelection, with text: String, changes: [WordTextChange] = []) throws -> WordPoint {
        guard selection.start.paragraph == selection.end.paragraph else {
            return try replaceText(in: WordSelection(at: delete(selection)), with: text, changes: changes)
        }
        var (place, content) = try editable(selection.start.paragraph)
        let look = changes.isEmpty ? nil : look(changes, in: place)
        let start = selection.start.offset, end = min(selection.end.offset, content.length)
        let caret: Int
        if start < end {
            try Self.requireRemovable(content, start..<end)
            // 先写在选中的第一个字后面，再删掉选中的：新的字接着它的格式，整个替换一个链接的字也还是链接。
            let first = min(end, start + (content.text.utf16.count > start ? Self.firstCharacterLength(of: content.text, at: start) : 1))
            let length = content.insert(text, at: first, look: look) - first
            content.delete((first + length)..<(end + length))
            content.delete(start..<first)
            caret = start + length
        } else {
            caret = content.insert(text, at: start, look: look)
        }
        replace(place, with: [.element(content.rebuilt())])
        return WordPoint(paragraph: selection.start.paragraph, offset: caret)
    }

    private static func firstCharacterLength(of text: String, at offset: Int) -> Int {
        let index = String.Index(utf16Offset: offset, in: text)
        return text.unicodeScalars.indices.contains(index) ? text.unicodeScalars[index].utf16.count : 1
    }

    // MARK: - 删

    /// 删掉选中的，返回光标该在哪。
    @discardableResult
    public mutating func delete(_ selection: WordSelection) throws -> WordPoint {
        guard !selection.isCollapsed else { return selection.start }
        var (place, first) = try editable(selection.start.paragraph)
        if selection.start.paragraph == selection.end.paragraph {
            try Self.requireRemovable(first, selection.start.offset..<selection.end.offset)
            first.delete(selection.start.offset..<selection.end.offset)
            replace(place, with: [.element(first.rebuilt())])
            return selection.start
        }
        for (paragraph, range, part) in try spans(of: selection) {
            guard let names = names(in: part) else { throw WordEditError.unsupportedPlace }
            try Self.requireRemovable(WordParagraph(paragraph, names: names), range)
        }
        let (endPlace, last) = try editable(selection.end.paragraph)
        guard place.part == endPlace.part, let names = names(in: place.part) else { throw WordEditError.unsupportedPlace }
        let children = place.parent.children
        let from = children.firstIndex { $0.element?.id == selection.start.paragraph }
        let to = children.firstIndex { $0.element?.id == selection.end.paragraph }
        guard place.parent.id == endPlace.parent.id, let from, let to, from < to,
              !children[from..<to].contains(where: { $0.element.map(Self.endsSection) == true }) else {
            // 两头不在一层（一头在表格里），或者中间隔着分节符：只清空字，表格和分节都留着。
            for (paragraph, range, _) in try spans(of: selection) where !range.isEmpty {
                var (place, content) = try editable(paragraph.id)
                content.delete(range)
                replace(place, with: [.element(content.rebuilt())])
            }
            return selection.start
        }
        for node in children[(from + 1)..<to] { if let element = node.element { try Self.requireRemovable(element) } }
        first.delete(selection.start.offset..<first.length)
        let (head, tail) = last.split(at: selection.end.offset)
        let between = children[(from + 1)..<to].flatMap { Self.markers(in: $0, names: names) }
        // 整段删到开头的，留下的是后一段：用它自己的样式。
        let style = selection.start.offset == 0 && !tail.isBlank ? last.properties : first.properties
        first.append(WordParagraph.orphans(in: between + head.items))
        first.append(tail)
        let merged = first.rebuilt(properties: .some(properties(style, carryingSectionOf: last.properties, names: names)))
        replace(Place(part: place.part, path: place.path.dropLast()), with: [.element(place.parent.with(children:
            Array(children[..<from]) + [.element(merged)] + Array(children[(to + 1)...])))])
        return selection.start
    }

    /// 在一段的开头按退格。列表项先变回普通段落，再按一次才接到上一段后面，和 Word 一样。
    public mutating func deleteBackward(at paragraph: Int) throws -> WordPoint {
        let (place, content) = try editable(paragraph)
        let start = WordPoint(paragraph: paragraph, offset: 0)
        if numbering(of: content.properties) != nil {
            try setList(nil, in: WordSelection(at: start))
            return start
        }
        guard let previous = neighbour(of: place, step: -1) else { return start }
        if previous.isParagraph { return try join(previous.id, paragraph) ?? start }
        // 表格后面的空段落：删掉它，光标回到表格最后一格。表格后面总得有一段，最后那一段不能删。
        guard previous.isTable, content.isBlank, !Self.endsSection(place.element), neighbour(of: place, step: 1)?.isParagraph == true,
              let cell = Self.paragraphs(in: previous).last, let names = names(in: place.part) else { return start }
        replace(place, with: [])
        return WordPoint(paragraph: cell.id, offset: WordParagraph(cell, names: names).length)
    }

    /// 在一段的末尾按向前删除：下一段接上来。
    public mutating func deleteForward(at paragraph: Int) throws -> WordPoint {
        let (place, content) = try editable(paragraph)
        let end = WordPoint(paragraph: paragraph, offset: content.length)
        guard let next = neighbour(of: place, step: 1), next.isParagraph else { return end }
        return try join(paragraph, next.id) ?? end
    }

    /// 前面（后面）挨着的那一块。中间只隔着书签这类看不见的边界可以越过去；独立的公式、嵌进来的文档这些也是一块，不能当没看见。
    private func neighbour(of place: Place, step: Int) -> MarkupElement? {
        let children = place.parent.children
        guard var index = children.firstIndex(where: { $0.element === place.element }) else { return nil }
        index += step
        while children.indices.contains(index) {
            // sectPr、tcPr 是这一层自己的属性，不是一块内容。
            if let element = children[index].element, !Self.isBoundary(element), !["sectPr", "tcPr"].contains(element.local) { return element }
            index += step
        }
        return nil
    }

    private static func isBoundary(_ element: MarkupElement) -> Bool {
        element.namespace == .word && (element.local.hasSuffix("Start") || element.local.hasSuffix("End") || element.local == "proofErr")
    }

    /// 一块里所有看不见的标记，段落外面单独放着的也算。
    private static func markers(in node: MarkupNode, names: WordNames) -> [WordParagraph.Item] {
        guard let element = node.element else { return [] }
        if element.isParagraph { return WordParagraph(element, names: names).items }
        if isBoundary(element) { return [WordParagraph.Item(chain: [], node: node, text: "", kind: .marker)] }
        return element.children.flatMap { markers(in: $0, names: names) }
    }

    /// 两段接成一段。返回接上的地方；中间是分节符就不接，返回 nil。
    private mutating func join(_ first: Int, _ second: Int) throws -> WordPoint? {
        var (place, head) = try editable(first)
        let (_, tail) = try editable(second)
        guard !Self.endsSection(place.element), let names = names(in: place.part) else { return nil }
        let children = place.parent.children
        guard let from = children.firstIndex(where: { $0.element?.id == first }), let to = children.firstIndex(where: { $0.element?.id == second }) else {
            return nil
        }
        // 两段中间的边界标记搬进合好的这一段；还有别的东西隔着就不接。
        let between = children[(from + 1)..<to]
        guard between.allSatisfy({ $0.element.map(Self.isBoundary) ?? true }) else { return nil }
        head.append(between.flatMap { Self.markers(in: $0, names: names) })
        let offset = head.length
        // 空段落接上来的，留下有字的那一段：它的样式和编号都不变。
        let keepsSecond = head.isBlank
        let merged: MarkupElement
        if keepsSecond {
            var body = head
            body.append(tail)
            merged = WordParagraph(tail.element, items: body.items, names: names).rebuilt()
        } else {
            head.append(tail)
            merged = head.rebuilt(properties: .some(properties(head.properties, carryingSectionOf: tail.properties, names: names)))
        }
        replace(Place(part: place.part, path: place.path.dropLast()), with: [.element(place.parent.with(children:
            Array(children[..<from]) + [.element(merged)] + Array(children[(to + 1)...])))])
        return WordPoint(paragraph: merged.id, offset: offset)
    }

    /// 整块删掉（AI 删几段、界面删一张表）。每一层至少留一段：空的单元格、空的正文 Word 打不开。
    public mutating func deleteBlocks(_ ids: [Int]) throws {
        if let lock { throw WordEditError.locked(lock) }
        for id in ids {
            guard let place = place(of: id), let names = names(in: place.part) else { throw WordEditError.missingParagraph }
            guard !place.path.contains(where: WordParagraph.isFixed) else { throw WordEditError.unsupportedPlace }
            let element = place.element
            try Self.requireRemovable(element)
            let orphans = WordParagraph.orphans(in: Self.markers(in: .element(element), names: names))
            let isLast = !place.parent.elements.contains { $0 !== element && ($0.isParagraph || $0.isTable) }
            let followsTable = neighbour(of: place, step: -1)?.isTable == true && neighbour(of: place, step: 1) == nil
            if Self.endsSection(element) || (element.isParagraph && followsTable) || isLast {
                let empty = WordParagraph(element.isParagraph ? element : names.make("p"), items: orphans, names: names)
                replace(place, with: [.element(empty.rebuilt())])
            } else if !orphans.isEmpty, let host = neighbour(of: place, step: 1) ?? neighbour(of: place, step: -1), host.isParagraph {
                var (hostPlace, content) = try editable(host.id)
                content.prepend(orphans)
                replace(hostPlace, with: [.element(content.rebuilt())])
                if let place = self.place(of: id) { replace(place, with: []) }
            } else {
                replace(place, with: [])
            }
        }
    }

    // MARK: - 回车

    /// 拆成两段，返回新的光标位置。
    @discardableResult
    public mutating func insertBreak(in selection: WordSelection) throws -> WordPoint {
        let point = try delete(selection)
        let (place, content) = try editable(point.paragraph)
        guard let names = names(in: place.part) else { throw WordEditError.unsupportedPlace }
        let own = content.properties
        if content.isBlank, numbering(of: own) != nil {
            try setList(nil, in: WordSelection(at: point))   // 空的列表项上按回车：列表到这里为止
            return point
        }
        // 原来那个段落标记归后一半，标记上的修订（谁插入、谁删的）也跟着它，新的标记上不能再来一份。
        let plain = own?.replacingProperty("sectPr", with: nil, order: WordOrder.paragraph).replacingProperty("pPrChange", with: nil, order: WordOrder.paragraph)
            .withPlainMark()
        if point.offset == 0, content.length > 0 {
            // 光标在最前面：上面多一个空段落，字还是原来那一段（AI 手里的编号也就还对得上）。
            replace(place, with: [.element(names.make("p", [], plain.map { [.element($0)] } ?? [])), .element(place.element)])
            return point
        }
        let (head, tail) = content.split(at: point.offset)
        var following = own
        // 标题后面回车，新的一段是正文：样式里写着下一段用哪个。
        let style = own?.child("pStyle")?["val"]
        if point.offset >= content.length, let next = style.flatMap({ styleSheet.styles[$0]?.element.child("next")?["val"] }), next != style,
           styleSheet.styles[next] != nil {
            let isDefault = next == styleSheet.defaultParagraph
            following = isDefault ? nil : names.make("pPr", [], [.element(names.value("pStyle", next))])
        }
        let new = tail.rebuiltAsNew(properties: properties(following, carryingSectionOf: own, names: names))
        replace(place, with: [.element(head.rebuilt(properties: .some(plain))), .element(new)])
        return WordPoint(paragraph: new.id, offset: 0)
    }

    // MARK: - 字的格式

    public mutating func format(_ selection: WordSelection, _ change: WordTextChange) throws {
        let spans = try spans(of: selection)
        for (index, span) in spans.enumerated() {
            var (place, content) = try editable(span.paragraph.id)
            guard let look = look([change], in: place), let names = names(in: place.part) else { continue }
            content.format(span.range, look)
            // 段落标记也选中了的（后面还有选中的段落），或者整段是空的：标记的格式一起改，列表的编号、接着打的字才跟得上。
            var own = content.properties
            if index < spans.count - 1 || content.length == 0 {
                let mark = look(own?.child("rPr")).map { names.make("rPr", [], $0.children) }
                own = (own ?? names.make("pPr")).replacingProperty("rPr", with: mark, order: WordOrder.paragraph)
                if own?.children.isEmpty == true { own = nil }
            }
            replace(place, with: [.element(content.rebuilt(properties: .some(own)))])
        }
    }

    /// 把几种改动合成一个「旧格式 → 新格式」。
    func look(_ changes: [WordTextChange], in place: Place) -> ((MarkupElement?) -> MarkupElement?)? {
        guard let names = names(in: place.part) else { return nil }
        let base = styleSheet.base(paragraphStyle: place.element.child("pPr")?.child("pStyle")?["val"])
        let sheet = styleSheet
        return { look in changes.reduce(look) { Self.apply($1, to: $0, base: base, sheet: sheet, names: names) } }
    }

    private static func apply(_ change: WordTextChange, to look: MarkupElement?, base: WordTextLook, sheet: WordStyleSheet, names: WordNames) -> MarkupElement? {
        var result = look ?? names.make("rPr")
        func set(_ name: String, _ new: MarkupElement?) { result = result.replacingProperty(name, with: new, order: WordOrder.run) }
        /// 样式本来就是这样的，不用再写一遍；样式相反的，明写出来。
        func toggle(_ element: String, complex: String?, _ on: Bool, _ value: (WordTextLook) -> Bool) {
            set(element, nil)
            if let complex { set(complex, nil) }
            guard value(sheet.look(base, run: result)) != on else { return }
            set(element, names.value(element, on ? nil : "0"))
            if let complex { set(complex, names.value(complex, on ? nil : "0")) }
        }
        func vertical(_ name: String, _ on: Bool) { set("vertAlign", on ? names.value("vertAlign", name) : nil) }
        switch change {
        case .bold(let on): toggle("b", complex: "bCs", on) { $0.bold }
        case .italic(let on): toggle("i", complex: "iCs", on) { $0.italic }
        case .strike(let on):
            set("dstrike", nil)
            toggle("strike", complex: nil, on) { $0.strike }
        case .underline(let on):
            set("u", nil)
            let inherited = sheet.look(base, run: result).underline != nil
            if inherited != on { set("u", names.value("u", on ? "single" : "none")) }
        case .superscript(let on): vertical("superscript", on)
        case .subscripted(let on): vertical("subscript", on)
        case .color(let color):
            set("color", nil)
            if color != nil || sheet.look(base, run: result).color != nil { set("color", names.value("color", color ?? "auto")) }
        case .highlight(let name): set("highlight", name.map { names.value("highlight", $0) })
        case .size(let points):
            let half = String(Int((min(max(points, 1), 1638) * 2).rounded()))
            set("sz", names.value("sz", half))
            set("szCs", names.value("szCs", half))
        case .font(let font):
            set("rFonts", names.make("rFonts", ["ascii", "hAnsi", "eastAsia", "cs"].map { ($0, font) }))
        case .plain:
            // 字符样式里链接的样子留着，别的都清掉。
            result = result.with(children: result.children.filter { ["rStyle", "lang", "noProof"].contains($0.element?.local ?? "") })
        }
        return result.children.isEmpty ? nil : result
    }

    // MARK: - 段落的格式

    /// 逐段换段落属性。
    mutating func changeProperties(in selection: WordSelection, _ change: (MarkupElement, WordNames) throws -> MarkupElement) throws {
        for (paragraph, _, _) in try spans(of: selection) {
            let (place, content) = try editable(paragraph.id)
            guard let names = names(in: place.part) else { continue }
            let new = try change(content.properties ?? names.make("pPr"), names)
            replace(place, with: [.element(content.rebuilt(properties: .some(new.children.isEmpty ? nil : new)))])
        }
    }

    /// left、center、right、both（两端对齐）。
    public mutating func align(_ selection: WordSelection, _ alignment: String) throws {
        let sheet = styleSheet
        try changeProperties(in: selection) { own, names in
            let bare = own.replacingProperty("jc", with: nil, order: WordOrder.paragraph)
            let inherited = sheet.look(paragraph: bare, level: { _ in nil }).align ?? "left"
            return Self.plainAlignment(inherited) == alignment ? bare
                : bare.replacingProperty("jc", with: names.value("jc", alignment), order: WordOrder.paragraph)
        }
    }

    /// start、end 是新写法，意思和 left、right 一样；distribute 也是两端对齐的一种。
    static func plainAlignment(_ value: String?) -> String {
        switch value {
        case "center": "center"
        case "right", "end": "right"
        case "both", "distribute", "lowKashida", "mediumKashida", "highKashida", "thaiDistribute": "both"
        default: "left"
        }
    }

    /// 整体往右（负的往左）挪几级。列表项换级别，别的段落每级半英寸。
    public mutating func indent(_ selection: WordSelection, by steps: Int) throws {
        let sheet = styleSheet
        let before = self
        try changeProperties(in: selection) { own, names in
            if let list = before.numbering(of: own) {
                let level = min(8, max(0, list.level + steps))
                return own.replacingProperty("numPr", with: Self.numbering(list.id, level: level, names: names), order: WordOrder.paragraph)
            }
            let left = max(0, sheet.look(paragraph: own, level: { _ in nil }).left + Double(steps) * 36)
            let old = own.child("ind") ?? names.make("ind")
            let kept = old.attributes.filter { !["left", "start", "leftChars", "startChars"].contains($0.local) }
            let new = old.with(attributes: [MarkupAttribute(names.attribute + "left", String(Int(left * 20)), namespace: .word)] + kept)
            return own.replacingProperty("ind", with: new, order: WordOrder.paragraph)
        }
    }

    /// 换段落样式。`nil` 是正文。字上直接写着的字号、粗细、颜色、字体一起清掉，不然标题看起来还是原来的样子；斜体、下划线、链接留着。
    public mutating func setStyle(_ selection: WordSelection, _ style: String?) throws {
        for (paragraph, _, _) in try spans(of: selection) {
            var (place, content) = try editable(paragraph.id)
            guard let names = names(in: place.part) else { continue }
            content.format(0..<content.length) { look in
                guard var look else { return nil }
                for name in ["sz", "szCs", "b", "bCs", "color", "rFonts", "spacing"] { look = look.replacingProperty(name, with: nil, order: WordOrder.run) }
                return look.children.isEmpty ? nil : look
            }
            var own = content.properties ?? names.make("pPr")
            for name in ["ind", "spacing", "outlineLvl", "rPr"] { own = own.replacingProperty(name, with: nil, order: WordOrder.paragraph) }
            own = own.replacingProperty("pStyle", with: style.map { names.value("pStyle", $0) }, order: WordOrder.paragraph)
            replace(place, with: [.element(content.rebuilt(properties: .some(own.children.isEmpty ? nil : own)))])
        }
    }
}

extension WordParagraph {
    init(_ element: MarkupElement, items: [Item], names: WordNames) {
        self.init(element, names: names)
        replaceItems(items)
    }
}
