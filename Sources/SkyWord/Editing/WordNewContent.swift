import Foundation
import SkyOPC

/// 要加进文档的内容：AI 写的、粘贴来的、新建的。只说是什么，长什么样照着文档里已有的来。
public struct WordNewRun: Equatable, Sendable {
    public var text: String
    public var bold = false, italic = false, underline = false, strike = false, code = false
    public var link: String?

    public init(_ text: String, bold: Bool = false, italic: Bool = false, underline: Bool = false, strike: Bool = false, code: Bool = false, link: String? = nil) {
        self.text = text
        self.bold = bold
        self.italic = italic
        self.underline = underline
        self.strike = strike
        self.code = code
        self.link = link
    }
}

public enum WordNewBlock: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case body, quote, heading(Int), bullet(Int), numbered(Int)
    }

    case paragraph(Kind, [WordNewRun])
    case table([[[WordNewRun]]], hasHeader: Bool)
    case pageBreak
}

extension WordFile {
    /// 新内容抄谁的样子。中文合同、公文多半不用样式，字体字号缩进都直接写在每一段上，所以要抄现成的段落，光套样式名会很突兀。
    private struct Template {
        var paragraph: MarkupElement?
        var run: MarkupElement?
    }

    /// 加在某一块后面（`nil` 是文档末尾），返回新加的每一块。
    @discardableResult
    public mutating func insertBlocks(_ blocks: [WordNewBlock], after anchor: Int?) throws -> [Int] {
        if let lock { throw WordEditError.locked(lock) }
        guard let body, let names = names(in: main) else { throw WordEditError.unsupportedPlace }
        let last = body.elements.last { $0.isParagraph || $0.isTable || ($0.namespace == .word && ["sdt", "customXml"].contains($0.local)) }
        guard let anchor = anchor ?? last?.id else {
            let new = try elements(blocks, near: nil, in: main)
            guard let place = place(of: body.id) else { throw WordEditError.unsupportedPlace }
            replace(place, with: [.element(body.with(children: new.map { .element($0) } + body.children))])
            return new.map(\.id)
        }
        guard let place = place(of: anchor) else { throw WordEditError.missingParagraph }
        guard !place.path.contains(where: WordParagraph.isFixed) else { throw WordEditError.unsupportedPlace }
        var new = try elements(blocks, near: place.element, in: place.part)
        guard let place = self.place(of: anchor) else { throw WordEditError.missingParagraph }
        // 表格后面得有一段，不然两张表粘在一起，或者单元格、正文以表格结尾。
        if new.last?.isTable == true, neighbourAfter(place)?.isParagraph != true { new.append(names.make("p")) }
        replace(place, with: [.element(place.element)] + new.map { .element($0) })
        return new.map(\.id)
    }

    private func neighbourAfter(_ place: Place) -> MarkupElement? {
        let elements = Array(place.parent.elements)
        guard let index = elements.firstIndex(where: { $0 === place.element }), index + 1 < elements.count else { return nil }
        return elements[index + 1]
    }

    /// 一段换成新的内容。段落的样式、编号都不变，只换字；`blocks` 有好几块的，多出来的加在后面。
    @discardableResult
    public mutating func replaceParagraph(_ id: Int, with blocks: [WordNewBlock]) throws -> [Int] {
        let (place, content) = try editable(id)
        guard case .paragraph(let kind, let runs)? = blocks.first, let names = names(in: place.part) else {
            let new = try insertBlocks(blocks, after: id)
            try deleteBlocks([id])
            return new
        }
        guard !content.removesKept(0..<content.length), !Self.joinsNext(place.element) else { throw WordEditError.unsupportedPlace }
        let look = Self.commonLook(content)
        var next = content
        next.delete(0..<content.length)
        let isLinked = place.part == main
        for run in runs {
            let item = try inline(run, look: look, names: names, linked: isLinked)
            next.append([WordParagraph.Item(chain: [], node: .element(item), text: run.text, kind: .marker)])
        }
        guard let place = self.place(of: id) else { throw WordEditError.missingParagraph }
        replace(place, with: [.element(next.rebuilt())])
        let all = WordSelection(start: WordPoint(paragraph: id, offset: 0), end: WordPoint(paragraph: id, offset: .max))
        switch kind {
        case .heading(let level) where styleSheet.headingLevel(content.properties) != level: try setStyle(all, headingStyle(level))
        case .bullet(let level) where listKind(content.properties) != .bullet: try setList(.bullet, in: all); try indent(all, by: level)
        case .numbered(let level) where listKind(content.properties) != .numbered: try setList(.numbered, in: all); try indent(all, by: level)
        default: break
        }
        return [id] + (blocks.count > 1 ? try insertBlocks(Array(blocks.dropFirst()), after: id) : [])
    }

    /// 段落标记被修订删掉了、还没定：接受修订以后它和下一段是同一段，读给 AI 的也是合在一起的一块，单独换掉这一段会剩下半截。
    public static func joinsNext(_ paragraph: MarkupElement) -> Bool { paragraph.child("pPr")?.child("rPr")?.child("del") != nil }
    public func joinsNext(_ paragraph: Int) -> Bool { place(of: paragraph).map { Self.joinsNext($0.element) } ?? false }

    /// 粘贴：接在光标处。只有一段普通文字的并进这一段，多段的把这一段拆开、夹在中间。
    public mutating func insert(_ blocks: [WordNewBlock], in selection: WordSelection) throws -> WordPoint {
        if blocks.count == 1, case .paragraph(.body, let runs) = blocks[0] {
            var point = selection.isCollapsed ? selection.start : try delete(selection)
            for run in runs {
                var changes: [WordTextChange] = []
                if run.bold { changes.append(.bold(true)) }
                if run.italic { changes.append(.italic(true)) }
                if run.underline { changes.append(.underline(true)) }
                if run.strike { changes.append(.strike(true)) }
                let end = try replaceText(in: WordSelection(at: point), with: run.text, changes: changes)
                if let link = run.link { try setLink(link, in: WordSelection(start: point, end: end)) }
                point = end
            }
            return point
        }
        let point = try delete(selection)
        let tail = try insertBreak(in: WordSelection(at: point))
        // 光标在段首时 insertBreak 把空段落放在上面，原来那一段不动。
        let anchor: Int
        if tail.paragraph == point.paragraph {
            guard let place = place(of: point.paragraph) else { throw WordEditError.missingParagraph }
            let elements = Array(place.parent.elements)
            guard let index = elements.firstIndex(where: { $0 === place.element }), index > 0 else { throw WordEditError.unsupportedPlace }
            anchor = elements[index - 1].id
        } else {
            anchor = point.paragraph
        }
        let new = try insertBlocks(blocks, after: anchor)
        // 拆出来的空段落用不着了：上面那段本来就空的，或者下面没剩东西。
        if text(of: anchor)?.isEmpty == true { try deleteBlocks([anchor]) }
        guard let last = new.last(where: { place(of: $0)?.element.isParagraph == true }) else { return tail }
        if tail.paragraph != point.paragraph, text(of: tail.paragraph)?.isEmpty == true { try deleteBlocks([tail.paragraph]) }
        return WordPoint(paragraph: last, offset: text(of: last)?.utf16.count ?? 0)
    }

    /// 粘贴纯文字：一行一段，样式都跟着光标所在的那一段。
    public mutating func insert(lines text: String, in selection: WordSelection) throws -> WordPoint {
        let lines = WordParagraph.cleaned(text).split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count <= 20_000 else { throw WordEditError.unsupportedPlace }
        var point = selection
        for (index, line) in lines.enumerated() {
            if index > 0 { point = WordSelection(at: try insertBreak(in: point)) }
            point = WordSelection(at: try replaceText(in: point, with: String(line)))
        }
        return point.start
    }

    // MARK: - 做出元素

    private mutating func elements(_ blocks: [WordNewBlock], near reference: MarkupElement?, in part: String) throws -> [MarkupElement] {
        guard let names = names(in: part), let root = trees[part]?.root else { throw WordEditError.unsupportedPlace }
        let all = Self.paragraphs(in: root).map { WordParagraph($0, names: names) }
        let position = reference.flatMap { reference in
            let last = Self.paragraphs(in: reference).last ?? reference
            return all.firstIndex { $0.element.id == last.id }
        }
        // 从近到远找能抄的：自己，往后，再往前。
        let nearest = position.map { [all[$0]] + all[($0 + 1)...] + all[..<$0].reversed() } ?? all
        func isBody(_ paragraph: WordParagraph) -> Bool {
            !paragraph.isBlank && styleSheet.headingLevel(paragraph.properties) == nil && numbering(of: paragraph.properties) == nil
                && !["Title", "Subtitle", "TOC", "Caption"].contains { name in
                    styleSheet.styles[paragraph.properties?.child("pStyle")?["val"] ?? ""]?.name.localizedCaseInsensitiveContains(name) == true
                }
        }
        let body = nearest.first(where: isBody).map { template($0, names: names, keepsLook: false) } ?? Template()
        var lists: [WordListKind: String] = [:]
        // 插在一个列表项后面的同类项，接着它编号。
        if let reference, reference.isParagraph, let kind = listKind(reference.child("pPr")), let list = numbering(of: reference.child("pPr")) { lists[kind] = list.id }

        var result: [MarkupElement] = []
        for block in blocks {
            switch block {
            case .pageBreak:
                result.append(names.make("p", [], [names.node("r", [], [names.node("br", [("type", "page")])])]))
            case .table(let rows, let hasHeader):
                result.append(try table(rows, hasHeader: hasHeader, look: body.run, names: names, linked: part == main))
            case .paragraph(let kind, let runs):
                var own = body
                switch kind {
                case .body: break
                case .quote:
                    if let style = styleSheet.style(named: "Quote")?.id {
                        own.paragraph = names.make("pPr", [], [.element(names.value("pStyle", style))])
                    } else {
                        own.paragraph = (own.paragraph ?? names.make("pPr")).replacingProperty("ind", with: names.make("ind", [("left", "720"), ("right", "720")]), order: WordOrder.paragraph)
                    }
                case .heading(let level):
                    if let same = nearest.first(where: { !$0.isBlank && styleSheet.headingLevel($0.properties) == level }) {
                        own = template(same, names: names, keepsLook: true)
                    } else {
                        own = Template(paragraph: names.make("pPr", [], [.element(names.value("pStyle", try headingStyle(level)))]))
                    }
                case .bullet(let level), .numbered(let level):
                    let wanted: WordListKind = if case .bullet = kind { .bullet } else { .numbered }
                    // 换了一种列表就重新编号；中间隔着正文的也是两个列表。
                    let id = try lists[wanted] ?? newList(wanted)
                    lists = lists.filter { $0.key == wanted }
                    lists[wanted] = id
                    var properties = own.paragraph ?? names.make("pPr")
                    if let style = styleSheet.style(named: "List Paragraph")?.id { properties = properties.replacingProperty("pStyle", with: names.value("pStyle", style), order: WordOrder.paragraph) }
                    own.paragraph = properties.replacingProperty("ind", with: nil, order: WordOrder.paragraph)
                        .replacingProperty("numPr", with: Self.numbering(id, level: min(8, max(0, level)), names: names), order: WordOrder.paragraph)
                }
                if case .bullet = kind {} else if case .numbered = kind {} else { lists = [:] }
                let content = try runs.map { try MarkupNode.element(inline($0, look: own.run, names: names, linked: part == main)) }
                result.append(names.make("p", [], (own.paragraph.map { [.element($0)] } ?? []) + content))
            }
        }
        return result
    }

    private func template(_ paragraph: WordParagraph, names: WordNames, keepsLook: Bool) -> Template {
        var properties = paragraph.properties
        for name in ["sectPr", "pageBreakBefore", "framePr", "keepNext", "pPrChange"] + (keepsLook ? [] : ["numPr", "outlineLvl"]) {
            properties = properties?.replacingProperty(name, with: nil, order: WordOrder.paragraph)
        }
        properties = properties?.withPlainMark()
        var look = Self.commonLook(paragraph)
        for name in ["highlight", "u", "strike", "vertAlign", "rStyle", "shd"] + (keepsLook ? [] : ["b", "bCs", "i", "iCs"]) {
            look = look?.replacingProperty(name, with: nil, order: WordOrder.run)
        }
        return Template(paragraph: properties?.children.isEmpty == true ? nil : properties, run: look?.children.isEmpty == true ? nil : look)
    }

    /// 一段里占得最多的那种字的格式：开头几个字加粗的「说明：」不能算。
    private static func commonLook(_ paragraph: WordParagraph) -> MarkupElement? {
        var counts: [String: (length: Int, look: MarkupElement?)] = [:]
        for item in paragraph.items where item.kind == .text && !item.chain.contains(where: { $0.local == "hyperlink" }) {
            let look = item.run?.child("rPr")
            counts[look?.xml ?? "", default: (0, look)].length += item.length
        }
        return (counts.values.max { $0.length < $1.length }?.look ?? paragraph.properties?.child("rPr"))?.withoutRevisions()
    }

    /// 一小段字做成 run；有链接的外面再套一层。
    private mutating func inline(_ run: WordNewRun, look: MarkupElement?, names: WordNames, linked: Bool) throws -> MarkupElement {
        var own = look ?? names.make("rPr")
        func set(_ name: String, _ value: String? = nil) { own = own.replacingProperty(name, with: names.value(name, value), order: WordOrder.run) }
        if run.bold { set("b"); set("bCs") }
        if run.italic { set("i"); set("iCs") }
        if run.underline { set("u", "single") }
        if run.strike { set("strike") }
        if run.code {
            own = own.replacingProperty("rFonts", with: names.make("rFonts", [("ascii", "Consolas"), ("hAnsi", "Consolas"), ("cs", "Consolas")]), order: WordOrder.run)
        }
        let isLink = linked && run.link.map(Self.isWebLink) == true
        if isLink { own = linkLook(own, names: names) }
        var content = WordParagraph(names.make("p"), names: names)
        content.insert(run.text, at: 0, look: { _ in own.children.isEmpty ? nil : own })
        let text = content.rebuilt().elements.first { $0.isRun } ?? names.make("r")
        guard isLink, let link = run.link else { return text }
        return try hyperlink(link, names: names).with(children: [.element(text)])
    }

    // MARK: - 链接

    static func isWebLink(_ link: String) -> Bool {
        guard let parts = URLComponents(string: link), let scheme = parts.scheme?.lowercased() else { return false }
        return scheme == "mailto" ? !parts.path.isEmpty : ["http", "https"].contains(scheme) && parts.host?.isEmpty == false
    }

    private func linkLook(_ look: MarkupElement?, names: WordNames) -> MarkupElement {
        let own = look ?? names.make("rPr")
        if let style = styleSheet.style(named: "Hyperlink", type: "character")?.id { return own.replacingProperty("rStyle", with: names.value("rStyle", style), order: WordOrder.run) }
        return own.replacingProperty("color", with: names.value("color", "0563C1"), order: WordOrder.run)
            .replacingProperty("u", with: names.value("u", "single"), order: WordOrder.run)
    }

    /// `r:id` 的前缀直接声明在链接自己身上：有的文件根元素上没有声明。
    private mutating func hyperlink(_ link: String, names: WordNames) throws -> MarkupElement {
        let id = try addRelationship(type: "hyperlink", target: link, external: true)
        let namespace = wordNamespace.hasPrefix("http://purl.oclc.org/") ? "http://purl.oclc.org/ooxml/officeDocument/relationships"
            : "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        return MarkupElement(names.element + "hyperlink", .word, [MarkupAttribute("xmlns:r", namespace, namespace: .other), MarkupAttribute("r:id", id, namespace: .relationships),
                                                              MarkupAttribute(names.attribute + "history", "1", namespace: .word)])
    }

    /// 给选中的字加链接；`nil` 去掉。
    public mutating func setLink(_ link: String?, in selection: WordSelection) throws {
        guard selection.start.paragraph == selection.end.paragraph, !selection.isCollapsed else { throw WordEditError.unsupportedPlace }
        let (first, _) = try editable(selection.start.paragraph)
        guard let names = names(in: first.part) else { throw WordEditError.unsupportedPlace }
        if let link, first.part != main || !Self.isWebLink(link) { throw WordEditError.unsupportedPlace }
        let container = try link.map { try hyperlink($0, names: names) }
        var (place, content) = try editable(selection.start.paragraph)
        let range = selection.start.offset..<selection.end.offset
        let isLink = link != nil
        content.format(range) { look in
            guard !isLink else { return linkLook(look, names: names) }
            var look = look
            for name in ["rStyle", "color", "u"] { look = look?.replacingProperty(name, with: nil, order: WordOrder.run) }
            return look?.children.isEmpty == true ? nil : look
        }
        content.wrap(range, in: container, removing: "hyperlink")
        replace(place, with: [.element(content.rebuilt())])
    }

    // MARK: - 标题样式

    /// 标题用的样式。文档里没有就照 Word 的默认样子加一个：标题得是真的标题，目录、大纲、AI 才认得出来。
    public mutating func headingStyle(_ level: Int) throws -> String {
        let level = min(9, max(1, level))
        if let known = styleSheet.style(named: "heading \(level)")?.id { return known }
        guard let part = part(of: "styles"), let root = trees[part]?.root, let names = WordNames(root) else { throw WordEditError.unsupportedPlace }
        let id = styleSheet.styles["Heading\(level)"] == nil ? "Heading\(level)" : "SkyFolioHeading\(level)"
        let sizes = [32, 26, 24, 24, 22, 22, 21, 21, 21]
        var content = [names.node("name", [("val", "heading \(level)")])]
        if let normal = styleSheet.defaultParagraph { content += [names.node("basedOn", [("val", normal)]), names.node("next", [("val", normal)])] }
        content += [names.node("uiPriority", [("val", "9")]), names.node("qFormat"),
                    names.node("pPr", [], [names.node("keepNext"), names.node("keepLines"), names.node("spacing", [("before", level == 1 ? "360" : "240"), ("after", "80")]),
                                           names.node("outlineLvl", [("val", String(level - 1))])]),
                    names.node("rPr", [], [names.node("b"), names.node("bCs"), names.node("sz", [("val", String(sizes[level - 1]))]),
                                           names.node("szCs", [("val", String(sizes[level - 1]))])])]
        setRoot(root.with(children: root.children + [names.node("style", [("type", "paragraph"), ("styleId", id)], content)]), of: part)
        return id
    }

    // MARK: - 表格

    /// 正文一行有多宽（二十分之一磅）。
    var textWidth: Int {
        let section = body?.child("sectPr") ?? body.map(Self.paragraphs)?.compactMap { $0.child("pPr")?.child("sectPr") }.last
        // Word 的纸最宽 22 英寸（31,680）。
        func value(_ element: String, _ name: String, _ fallback: Int) -> Int { section?.child(element)?.integer(name, 0...31_680) ?? fallback }
        return max(2_000, value("pgSz", "w", 11_906) - value("pgMar", "left", 1_440) - value("pgMar", "right", 1_440))
    }

    private mutating func table(_ rows: [[[WordNewRun]]], hasHeader: Bool, look: MarkupElement?, names: WordNames, linked: Bool) throws -> MarkupElement {
        let columns = max(1, rows.map(\.count).max() ?? 1)
        let width = textWidth / columns
        let border = ["top", "left", "bottom", "right", "insideH", "insideV"].map {
            names.node($0, [("val", "single"), ("sz", "4"), ("space", "0"), ("color", "auto")])
        }
        var properties: [MarkupNode] = []
        let style = styleSheet.style(named: "Table Grid", type: "table")?.id
        if let style { properties.append(names.node("tblStyle", [("val", style)])) }
        properties.append(names.node("tblW", [("w", String(width * columns)), ("type", "dxa")]))
        if style == nil { properties.append(names.node("tblBorders", [], border)) }
        properties.append(names.node("tblLook", [("val", "04A0"), ("firstRow", hasHeader ? "1" : "0"), ("lastRow", "0"), ("firstColumn", "0"),
                                                 ("lastColumn", "0"), ("noHBand", "0"), ("noVBand", "1")]))
        let grid = names.node("tblGrid", [], (0..<columns).map { _ in names.node("gridCol", [("w", String(width))]) })
        var content: [MarkupNode] = [names.node("tblPr", [], properties), grid]
        for (index, row) in rows.enumerated() {
            var cells: [MarkupNode] = hasHeader && index == 0 ? [names.node("trPr", [], [names.node("tblHeader")])] : []
            for column in 0..<columns {
                let runs = column < row.count ? row[column] : []
                let inline = try runs.map { run -> MarkupNode in
                    var run = run
                    if hasHeader && index == 0 { run.bold = true }
                    return .element(try self.inline(run, look: look, names: names, linked: linked))
                }
                let mark = look.map { names.node("rPr", [], $0.children) }
                let own = names.node("pPr", [], [names.node("spacing", [("before", "0"), ("after", "0")])] + (mark.map { [$0] } ?? []))
                cells.append(names.node("tc", [], [names.node("tcPr", [], [names.node("tcW", [("w", String(width)), ("type", "dxa")])]),
                                                   names.node("p", [], [own] + inline)]))
            }
            content.append(names.node("tr", [], cells))
        }
        return names.make("tbl", [], content)
    }

    /// 在光标所在的那一段后面加一张空表，光标进第一格。
    public mutating func insertTable(rows: Int, columns: Int, at paragraph: Int) throws -> WordPoint {
        _ = try editable(paragraph)
        let new = try insertBlocks([.table(Array(repeating: Array(repeating: [], count: columns), count: rows), hasHeader: false)], after: paragraph)
        guard let table = new.first.flatMap({ place(of: $0)?.element }), let cell = Self.paragraphs(in: table).first else { throw WordEditError.unsupportedPlace }
        return WordPoint(paragraph: cell.id, offset: 0)
    }
}
