import Foundation
import SkyOPC

/// 把文档画成网页：三端共用一份画法。一段话是一个 `<p data-k="元素编号">`，里面每段同样格式的字是一个 `<span data-r>`，
/// 图片、脚注号这些整体算一个字的是 `data-a`。界面上看到的字和 `WordParagraph.text` 一一对应，光标位置才换算得过来。
///
/// 只照着大意画：不分页，浮动的图放在文字中间，文本框、图表、公式画成一个框。要看一模一样的版面，切到系统预览。
public struct WordPage {
    let file: WordFile
    let sheet: WordStyleSheet
    private let markers: [Int: String]
    private let gridLine: Double?
    let notes: [String: Int]
    /// 脚注里的段落是第几条的。
    private let ownNotes: [Int: Int]

    public init(_ file: WordFile) {
        self.file = file
        sheet = file.styleSheet
        let section = file.body?.child("sectPr") ?? file.body.map(WordFile.paragraphs)?.compactMap { $0.child("pPr")?.child("sectPr") }.last
        // 中文文档常用「对齐到网格」：一行至少占一格高。
        let grid = section?.child("docGrid")
        gridLine = ["lines", "linesAndChars", "snapToChars"].contains(grid?["type"] ?? "") ? grid?["linePitch"].flatMap(Double.init).map { $0 / 20 } : nil
        var notes: [String: Int] = [:]
        var markers: [Int: String] = [:]
        var numbering = WordNumbering(file.root(of: "numbering").map(WordElement.init))
        for story in file.stories {
            guard let root = file.trees[story.part]?.root else { continue }
            for paragraph in WordFile.paragraphs(in: root) {
                if let list = file.numbering(of: paragraph.child("pPr")),
                   let marker = numbering.marker(WordStyles.Properties(numbering: list.id, depth: list.level)), !marker.text.isEmpty {
                    markers[paragraph.id] = marker.text
                }
                guard story.kind == .body else { continue }
                Self.forEachReference(in: paragraph) { kind, id in
                    let key = kind + id
                    if notes[key] == nil { notes[key] = notes.keys.count { $0.hasPrefix(kind) } + 1 }
                }
            }
        }
        self.markers = markers
        self.notes = notes
        var own: [Int: Int] = [:]
        for story in file.stories where story.kind == .footnotes || story.kind == .endnotes {
            for note in file.trees[story.part]?.root.elements ?? [] {
                guard let number = notes[(story.kind == .footnotes ? "f" : "e") + (note["id"] ?? "")] else { continue }
                for paragraph in WordFile.paragraphs(in: note) { own[paragraph.id] = number }
            }
        }
        ownNotes = own
    }

    private static func forEachReference(in element: MarkupElement, _ body: (String, String) -> Void) {
        for child in element.elements {
            if child.namespace == .word, child.local == "footnoteReference" || child.local == "endnoteReference", let id = child["id"] {
                body(child.local == "footnoteReference" ? "f" : "e", id)
            } else if child.namespace == .word {
                forEachReference(in: child, body)
            }
        }
    }

    // MARK: - 整页

    /// 页面的宽和左右边距（磅）。
    public var size: (width: Double, margin: Double) {
        let width = Double(file.textWidth) / 20
        return (width, 72)
    }

    public func html() -> String {
        var html = ""
        let shown = headersAndFooters()
        for part in shown.headers { html += story(part, tag: "header") }
        html += story(file.main, tag: "main")
        for kind in [WordFile.Story.Kind.footnotes, .endnotes] {
            guard let part = file.stories.first(where: { $0.kind == kind })?.part, let root = file.trees[part]?.root else { continue }
            let prefix = kind == .footnotes ? "f" : "e"
            // 0 和 1 号是分隔线，不是脚注；正文里没人提到的也不画。
            let items = root.elements.filter { $0["id"].map { notes[prefix + $0] != nil } == true }
            guard !items.isEmpty else { continue }
            html += "<section class=\"notes\">" + items.sorted { notes[prefix + $0["id"]!]! < notes[prefix + $1["id"]!]! }.map { note in
                "<div data-c=\"\(note.id)\">" + blocks(in: note, part: part) + "</div>"
            }.joined() + "</section>"
        }
        for part in shown.footers { html += story(part, tag: "footer") }
        return html
    }

    private func story(_ part: String, tag: String) -> String {
        guard let root = file.trees[part]?.root, let container = part == file.main ? root.child("body") : root else { return "" }
        return "<\(tag) data-c=\"\(container.id)\">" + blocks(in: container, part: part) + "</\(tag)>"
    }

    /// 第一节的页眉和最后一节的页脚：每页都一样的东西画一遍就够了。空的不画。
    private func headersAndFooters() -> (headers: [String], footers: [String]) {
        let sections = (file.body.map(WordFile.paragraphs) ?? []).compactMap { $0.child("pPr")?.child("sectPr") } + [file.body?.child("sectPr")].compactMap { $0 }
        func parts(_ section: MarkupElement?, _ name: String) -> [String] {
            let isFirstDifferent = section?.child("titlePg").map { WordElement.onOff($0["val"] ?? "1") } ?? false
            return (isFirstDifferent ? ["first", "default"] : ["default"]).compactMap { type in
                section?.elements.first { $0.local == name && ($0["type"] ?? "default") == type }?.attribute("id", .relationships)
            }.compactMap { id in file.currentRelationships.first { $0.id == id }?.target }.filter { part in
                guard let root = file.trees[part]?.root, let names = file.names(in: part) else { return false }
                return WordFile.paragraphs(in: root).contains { !WordParagraph($0, names: names).isBlank }
            }
        }
        return (parts(sections.first, "headerReference"), parts(sections.last, "footerReference"))
    }

    // MARK: - 块

    /// 一层里要画的块：内容控件、别人插入的修订这些套子拆开，画里面的。
    static func shownBlocks(in container: MarkupElement) -> [MarkupElement] {
        container.elements.flatMap { element -> [MarkupElement] in
            if element.isParagraph || element.isTable { return [element] }
            if element.namespace == .math || (element.namespace == .word && element.local == "altChunk") { return [element] }
            guard element.namespace == .word, ["sdt", "sdtContent", "customXml", "ins", "moveTo"].contains(element.local) else { return [] }
            return shownBlocks(in: element)
        }
    }

    func blocks(in container: MarkupElement, part: String, table: [MarkupElement] = []) -> String {
        Self.shownBlocks(in: container).map { block($0, part: part, table: table) }.joined()
    }

    func block(_ element: MarkupElement, part: String, table: [MarkupElement] = []) -> String {
        if element.isParagraph { return paragraph(element, part: part, table: table) }
        if element.isTable { return self.table(element, part: part) }
        let label = element.namespace == .math ? Self.plainText(element) : String(localized: "Embedded document")
        return "<div class=\"box\" data-x=\"\(element.id)\" contenteditable=\"false\">\(Self.escaped(label))</div>"
    }

    public func marker(of paragraph: Int) -> String? { markers[paragraph] }
    var allMarkers: [Int: String] { markers }

    // MARK: - 段落

    private func paragraph(_ element: MarkupElement, part: String, table: [MarkupElement]) -> String {
        guard let names = file.names(in: part) else { return "" }
        let content = WordParagraph(element, names: names)
        let properties = content.properties
        let style = properties?.child("pStyle")?["val"]
        let conditions = table.compactMap { $0.child("rPr") }
        let base = sheet.base(paragraphStyle: style, table: conditions)
        let look = sheet.look(paragraph: properties, table: table.compactMap { $0.child("pPr") }, level: file.listIndent)
        var css = Self.css(look, base: base, gridLine: look.followsGrid ? gridLine : nil)
        let mark = sheet.look(base, run: properties?.child("rPr"))
        css += Self.css(base, over: nil)
        var attributes = "data-k=\"\(element.id)\""
        if let marker = markers[element.id] {
            attributes += " data-m=\"\(Self.escaped(marker))\""
            // 编号的格式：编号表里写的加上段落标记的。
            let level = file.numbering(of: properties).flatMap { file.listLevel($0.id, $0.level) }
            let own = sheet.look(mark, run: level?.child("rPr").map(Self.withoutSymbolFont))
            css += "--hang:\(Self.points(max(0, -look.firstLine)));--mark:\(own.bold ? 700 : 400) ;--mark-color:\(own.color.map { "#" + $0 } ?? "inherit");--mark-size:\(Self.points(own.size));"
        }
        if let level = sheet.headingLevel(properties) { attributes += " role=\"heading\" aria-level=\"\(level)\"" }
        if properties?.child("sectPr") != nil { attributes += " class=\"section\"" }
        if look.isRightToLeft { attributes += " dir=\"rtl\"" }

        var html = ""
        var open: (css: String, link: String?, text: String)?
        func close() {
            guard let run = open else { return }
            let link = run.link.map { " class=\"link\" title=\"\(Self.escaped($0))\"" } ?? ""
            html += "<span data-r\(link)\(run.css.isEmpty ? "" : " style=\"\(run.css)\"")>\(Self.escaped(run.text))</span>"
            open = nil
        }
        for item in content.items where item.length > 0 {
            let runLook = sheet.look(base, run: item.run?.child("rPr"))
            if item.kind == .object {
                close()
                html += object(item, part: part, look: runLook, paragraph: element.id)
                continue
            }
            let link = item.chain.first { $0.namespace == .word && $0.local == "hyperlink" }.map { destination($0, part: part) }
            let runCSS = Self.css(runLook, over: base) + (item.chain.contains { $0.local == "ins" } ? "text-decoration:underline #2e7d32;" : "")
            if open?.css == runCSS, open?.link == link { open?.text += item.text } else {
                close()
                open = (runCSS, link, item.text)
            }
        }
        close()
        if content.length == 0 {
            // 空段落也要有个壳：打进来的字直接就是段落标记的格式。
            html = "<span data-r style=\"\(Self.css(mark, over: base))\"><br></span>"
        } else if content.text.hasSuffix("\n") {
            html += "<br>"
        }
        return "<p \(attributes) style=\"\(css)\">\(html)</p>"
    }

    private static func withoutSymbolFont(_ look: MarkupElement) -> MarkupElement { look.replacingProperty("rFonts", with: nil, order: WordOrder.run) }

    private func destination(_ link: MarkupElement, part: String) -> String {
        if let id = link.attribute("id", .relationships), let target = file.relationships(of: part).first(where: { $0.id == id })?.target { return target }
        return "#" + (link["anchor"] ?? "")
    }

    // MARK: - 整体算一个字的

    private func object(_ item: WordParagraph.Item, part: String, look: WordTextLook, paragraph: Int) -> String {
        guard let element = item.element else { return "" }
        func wrap(_ body: String, _ name: String = "", _ style: String = "") -> String {
            "<span data-a contenteditable=\"false\"\(name.isEmpty ? "" : " class=\"\(name)\"")\(style.isEmpty ? "" : " style=\"\(style)\"")>\(body)</span>"
        }
        switch (element.namespace, element.local) {
        case (.word, "br"): return wrap("", element["type"] == "column" ? "break column" : "break")
        case (.word, "footnoteReference"), (.word, "endnoteReference"):
            let prefix = element.local == "footnoteReference" ? "f" : "e"
            return wrap(notes[prefix + (element["id"] ?? "")].map(String.init) ?? "*", "note")
        case (.word, "footnoteRef"), (.word, "endnoteRef"): return wrap(ownNotes[paragraph].map(String.init) ?? "*", "note")
        case (.word, "sym"):
            let code = element["char"].flatMap { UInt32($0, radix: 16) } ?? 0
            let known: [UInt32: String] = [0xF0B7: "•", 0xF0A7: "▪", 0xF0FC: "✓", 0xF0FB: "✗", 0xF0FE: "☑", 0xF0A8: "◻", 0xF06F: "☐", 0xF0D8: "➢", 0xF0E0: "→"]
            let symbol = known[code] ?? ((0xF000...0xF0FF).contains(code) ? "□" : Unicode.Scalar(code).map(String.init) ?? "□")
            return wrap(Self.escaped(symbol), "", Self.css(look, over: nil))
        case (.math, _): return wrap(Self.escaped(Self.plainText(element)), "box math")
        case (.word, "ruby"):
            let base = element.child("rubyBase").map(Self.plainText) ?? "", above = element.child("rt").map(Self.plainText) ?? ""
            return wrap("<ruby>\(Self.escaped(base))<rt>\(Self.escaped(above))</rt></ruby>", "", Self.css(look, over: nil))
        case (.word, "sdt"): return wrap(Self.escaped(Self.plainText(element)), "box fixed")
        default: return drawing(element, part: part, wrap: { wrap($0, $1, $2) })
        }
    }

    private func drawing(_ element: MarkupElement, part: String, wrap: (String, String, String) -> String) -> String {
        let source = element.namespace == .compatibility ? WordElement.branch(of: element, prefixes: declaredPrefixes(part)) ?? element : element
        let all = Self.descendants(of: source)
        // 文本框里的字照样给看，只是在这里改不了。
        let boxes = all.filter { $0.namespace == .word && $0.local == "txbxContent" }
        if !boxes.isEmpty {
            let text = boxes.flatMap(WordFile.shownParagraphs).map { Self.plainText($0) }.filter { !$0.isEmpty }.joined(separator: "\n")
            return wrap(text.isEmpty ? Self.escaped(String(localized: "Drawing")) : Self.escaped(text), "box frame", "")
        }
        let properties = all.first { $0.local == "docPr" }
        let description = properties?["descr"] ?? properties?["title"] ?? properties?["name"] ?? ""
        let picture = all.first { $0.namespace == .drawing && $0.local == "blip" }?.attribute("embed", .relationships)
            ?? all.first { $0.namespace == .vml && $0.local == "imagedata" }?.attribute("id", .relationships)
        guard let picture else {
            let kind = all.contains { $0.namespace == .chart } ? String(localized: "Chart") : all.contains { $0.namespace == .diagram } ? String(localized: "SmartArt")
                : element.local == "object" ? String(localized: "Embedded object") : String(localized: "Drawing")
            return wrap(Self.escaped(description.isEmpty ? kind : "\(kind): \(description)"), "box", "")
        }
        let extent = all.first { $0.namespace == .wordDrawing && $0.local == "extent" }
        func size(_ name: String) -> Double? { extent?[name].flatMap(Double.init).map { $0 / 12_700 } }
        var style = ""
        if let width = size("cx"), let height = size("cy"), width > 0, height > 0 { style = "width:\(Self.points(width));aspect-ratio:\(width)/\(height);" }
        let part = Data(part.utf8).map { String(format: "%02x", $0) }.joined()
        let image = "<img src=\"skyfolio-part://part/\(part)/\(Self.escaped(picture))\" alt=\"\(Self.escaped(description))\" draggable=\"false\" style=\"\(style)\">"
        // 靠边、文字绕着走的图，放在那一边。
        let anchor = all.first { $0.namespace == .wordDrawing && $0.local == "anchor" }
        let wraps = anchor?.elements.contains { ["wrapSquare", "wrapTight", "wrapThrough"].contains($0.local) } == true
        let side = anchor?.elements.first { $0.local == "positionH" }?.elements.first { $0.local == "align" }?.text
        return wrap(image, wraps ? (side == "right" ? "picture right" : side == "left" ? "picture left" : "picture") : "picture", "")
    }

    private func declaredPrefixes(_ part: String) -> [String: OfficeNamespace] {
        file.trees[part].map { WordElement.declared($0.root, over: [:]) } ?? [:]
    }

    private static func descendants(of element: MarkupElement) -> [MarkupElement] { element.elements.flatMap { [$0] + descendants(of: $0) } }

    static func plainText(_ element: MarkupElement) -> String {
        if element.local == "t" { return element.text }
        if element.namespace == .word, ["pPr", "rPr", "instrText", "delText", "sdtPr"].contains(element.local) { return "" }
        if element.namespace == .word, element.local == "tab" { return "\t" }
        if element.namespace == .word, element.local == "br" { return "\n" }
        return element.elements.map(plainText).joined()
    }

    // MARK: - 表格

    private func table(_ element: MarkupElement, part: String) -> String {
        let properties = element.child("tblPr")
        let chain = sheet.chain(properties?.child("tblStyle")?["val"] ?? sheet.defaultTable)
        func inherited(_ name: String) -> MarkupElement? {
            properties?.child(name) ?? chain.lazy.compactMap { $0.element.child("tblPr")?.child(name) }.first
        }
        let borders = inherited("tblBorders"), margins = inherited("tblCellMar")
        let look = properties?.child("tblLook")
        let bits = look?["val"].flatMap { Int($0, radix: 16) } ?? 0x04A0
        func isOn(_ name: String, _ bit: Int) -> Bool { look?[name].map(WordElement.onOff) ?? (bits & bit != 0) }
        let (firstRow, lastRow) = (isOn("firstRow", 0x20), isOn("lastRow", 0x40))
        let (firstColumn, lastColumn) = (isOn("firstColumn", 0x80), isOn("lastColumn", 0x100))
        let banded = !isOn("noHBand", 0x200)
        func condition(_ type: String) -> MarkupElement? {
            chain.lazy.compactMap { $0.element.elements.first { $0.local == "tblStylePr" && $0["type"] == type } }.first
        }

        let rows = element.elements.flatMap { row -> [MarkupElement] in
            if row.namespace == .word, row.local == "tr" { return [row] }
            return ["sdt", "customXml", "ins"].contains(row.local) ? Self.rows(in: row) : []
        }.filter { $0.child("trPr")?.child("del") == nil }
        let grid = element.child("tblGrid")?.elements.compactMap { $0["w"].flatMap(Double.init) }.map { $0 / 20 } ?? []
        // 先铺一遍网格：哪一格从第几列开始、往下合并几行。
        var placed: [[(cell: MarkupElement, start: Int, span: Int)]] = []
        for row in rows {
            var column = row.child("trPr")?.child("gridBefore")?["val"].flatMap(Int.init) ?? 0
            placed.append(Self.cells(in: row).map { cell in
                let span = min(256, max(1, cell.child("tcPr")?.child("gridSpan")?["val"].flatMap(Int.init) ?? 1))
                defer { column += span }
                return (cell, column, span)
            })
        }
        let columnCount = max(grid.count, placed.compactMap { $0.last.map { $0.start + $0.span } }.max() ?? 1)
        func isContinuation(_ cell: MarkupElement) -> Bool { cell.child("tcPr")?.child("vMerge").map { ($0["val"] ?? "continue") == "continue" } ?? false }

        var body = ""
        for (index, row) in rows.enumerated() {
            let height = row.child("trPr")?.child("trHeight")?["val"].flatMap(Double.init).map { $0 / 20 }
            body += "<tr data-k=\"\(row.id)\"\(height.map { " style=\"height:\(Self.points($0))\"" } ?? "")>"
            if let gap = placed[index].first?.start, gap > 0 { body += "<td class=\"gap\" colspan=\"\(gap)\" contenteditable=\"false\"></td>" }
            for (cell, start, span) in placed[index] {
                if isContinuation(cell), index > 0, placed[index - 1].contains(where: { $0.start == start && $0.span == span }) { continue }
                var rowSpan = 1
                if cell.child("tcPr")?.child("vMerge") != nil {
                    while index + rowSpan < rows.count, let below = placed[index + rowSpan].first(where: { $0.start == start && $0.span == span }), isContinuation(below.cell) { rowSpan += 1 }
                }
                let isLastRow = index + rowSpan == rows.count, isLastColumn = start + span >= columnCount
                // 后面的盖住前面的：整张表、横条、首末列、首末行。
                var conditions: [MarkupElement] = chain.reversed().map(\.element)
                if banded {
                    let band = index - (firstRow ? 1 : 0)
                    if band >= 0, !(lastRow && isLastRow), let look = condition(band.isMultiple(of: 2) ? "band1Horz" : "band2Horz") { conditions.append(look) }
                }
                if firstColumn, start == 0, let look = condition("firstCol") { conditions.append(look) }
                if lastColumn, isLastColumn, let look = condition("lastCol") { conditions.append(look) }
                if firstRow, index == 0, let look = condition("firstRow") { conditions.append(look) }
                if lastRow, isLastRow, let look = condition("lastRow") { conditions.append(look) }

                let own = cell.child("tcPr")
                var css = ""
                let edges = [("top", index == 0 ? "top" : "insideH"), ("bottom", isLastRow ? "bottom" : "insideH"),
                             ("left", start == 0 ? "left" : "insideV"), ("right", isLastColumn ? "right" : "insideV")]
                for (edge, general) in edges {
                    let logical = edge == "left" ? "start" : edge == "right" ? "end" : edge
                    func pick(_ element: MarkupElement?, _ names: [String]) -> WordBorder? { names.lazy.compactMap { WordBorder(element?.child($0)) }.first }
                    let special = conditions.reversed().lazy.compactMap { pick($0.child("tcPr")?.child("tcBorders"), [edge, logical]) }.first
                    let plain = general == "left" ? ["left", "start"] : general == "right" ? ["right", "end"] : [general]
                    let border = pick(own?.child("tcBorders"), [edge, logical]) ?? special ?? pick(borders, plain)
                    css += "border-\(edge):\(Self.css(border));"
                }
                let fill = own?.child("shd")?["fill"] ?? conditions.reversed().lazy.compactMap { $0.child("tcPr")?.child("shd")?["fill"] }.first
                if let fill, fill != "auto" { css += "background:#\(Self.escaped(fill));" }
                func margin(_ edge: String, _ logical: String, _ fallback: Double) -> Double {
                    let value = own?.child("tcMar").flatMap { $0.child(edge) ?? $0.child(logical) } ?? margins.flatMap { $0.child(edge) ?? $0.child(logical) }
                    return value?["w"].flatMap(Double.init).map { $0 / 20 } ?? fallback
                }
                css += "padding:\(Self.points(margin("top", "top", 0))) \(Self.points(margin("right", "end", 5.4))) \(Self.points(margin("bottom", "bottom", 0))) \(Self.points(margin("left", "start", 5.4)));"
                if let align = own?.child("vAlign")?["val"] { css += "vertical-align:\(align == "center" ? "middle" : align == "bottom" ? "bottom" : "top");" }
                body += "<td data-c=\"\(cell.id)\"\(span > 1 ? " colspan=\"\(span)\"" : "")\(rowSpan > 1 ? " rowspan=\"\(rowSpan)\"" : "") style=\"\(css)\">"
                    + blocks(in: cell, part: part, table: conditions) + "</td>"
            }
            body += "</tr>"
        }
        let total = grid.reduce(0, +)
        let columns = total > 0 ? "<colgroup>" + grid.map { "<col style=\"width:\(String(format: "%.3f", $0 / total * 100))%\">" }.joined() + "</colgroup>" : ""
        let align = inherited("jc")?["val"]
        let side = align == "center" ? "margin-inline:auto;" : align == "right" || align == "end" ? "margin-inline-start:auto;" : ""
        let style = (total > 0 ? "width:\(Self.points(total));table-layout:fixed;" : "") + side
        return "<div class=\"table\" data-k=\"\(element.id)\"><table style=\"\(style)\">\(columns)<tbody>\(body)</tbody></table></div>"
    }

    private static func rows(in element: MarkupElement) -> [MarkupElement] {
        element.elements.flatMap { $0.namespace == .word && $0.local == "tr" ? [$0] : ["sdtContent", "sdt", "customXml", "ins"].contains($0.local) ? rows(in: $0) : [] }
    }

    static func cells(in row: MarkupElement) -> [MarkupElement] {
        row.elements.flatMap { $0.namespace == .word && $0.local == "tc" ? [$0] : ["sdtContent", "sdt", "customXml", "ins"].contains($0.local) ? cells(in: $0) : [] }
    }

    /// 一张表里能写字的格子，从左到右、从上到下。竖着合并的只算最上面那一格。
    static func tableCells(of table: MarkupElement) -> [MarkupElement] {
        rows(in: table).flatMap(cells).filter { $0.child("tcPr")?.child("vMerge").map { $0["val"] == "restart" } ?? true }
    }

    // MARK: - CSS

    private static func points(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        return rounded == rounded.rounded() ? "\(Int(rounded))pt" : "\(rounded)pt"
    }

    private static func css(_ border: WordBorder?) -> String {
        guard let border, !border.isNone else { return "0" }
        let style = switch border.style {
        case "double", "triple", "thinThickSmallGap", "thickThinSmallGap": "double"
        case "dotted": "dotted"
        case let name where name.lowercased().contains("dash"): "dashed"
        default: "solid"
        }
        return "\(points(style == "double" ? max(2.25, border.width) : border.width)) \(style) #\(escaped(border.color ?? "000000"))"
    }

    private static func css(_ look: WordParagraphLook, base: WordTextLook, gridLine: Double?) -> String {
        var css = "margin:\(points(look.before)) \(points(look.right)) \(points(look.after)) \(points(look.left));"
        if let characters = look.firstLineCharacters { css += "text-indent:\(characters)em;" }
        else if look.firstLine != 0 { css += "text-indent:\(points(look.firstLine));" }
        switch look.align {
        case "center": css += "text-align:center;"
        case "right", "end": css += "text-align:end;"
        case "both", "distribute", "lowKashida", "mediumKashida", "highKashida": css += "text-align:justify;"
        default: break
        }
        if let exact = look.exactLine { css += "line-height:\(points(exact));" }
        else if let least = look.atLeastLine { css += "line-height:max(1.25em,\(points(least)));" }
        else if let gridLine, base.size * 1.3 <= gridLine { css += "line-height:\(points(gridLine * look.lines));" }
        else { css += "line-height:\((look.lines * 1.25 * 100).rounded() / 100);" }
        if let shade = look.shade { css += "background:#\(escaped(shade));" }
        for (edge, border) in look.borders.sorted(by: { $0.key < $1.key }) where ["top", "left", "bottom", "right"].contains(edge) { css += "border-\(edge):\(Self.css(border));" }
        return css
    }

    /// `base` 是段落已经写过的，只写不一样的地方。
    private static func css(_ look: WordTextLook, over base: WordTextLook?) -> String {
        var css = ""
        let plain = base ?? WordTextLook()
        if base == nil || look.latin != plain.latin || look.eastAsian != plain.eastAsian { css += "font-family:\(fontFamily(look));" }
        let isRaised = look.vertical == "superscript" || look.vertical == "subscript"
        if base == nil || look.size != plain.size || isRaised { css += "font-size:\(points(isRaised ? look.size * 0.65 : look.size));" }
        if look.bold != plain.bold { css += "font-weight:\(look.bold ? 700 : 400);" }
        if look.italic != plain.italic { css += "font-style:\(look.italic ? "italic" : "normal");" }
        if look.color != plain.color { css += "color:\(look.color.map { "#" + escaped($0) } ?? "#000");" }
        if isRaised { css += "vertical-align:\(look.vertical == "superscript" ? "super" : "sub");line-height:0;" }
        var lines: [String] = []
        if look.underline != nil { lines.append("underline" + (look.underline == "double" ? " double" : look.underline == "wave" ? " wavy" : look.underline?.hasPrefix("dot") == true ? " dotted" : "")) }
        if look.strike { lines.append("line-through") }
        if !lines.isEmpty { css += "text-decoration:\(lines.joined(separator: " "));" }
        if let background = look.highlight.flatMap({ highlights[$0] }) ?? look.shade.map({ "#" + escaped($0) }) { css += "background:\(background);" }
        if look.caps != plain.caps { css += "text-transform:\(look.caps ? "uppercase" : "none");" }
        if look.smallCaps != plain.smallCaps { css += "font-variant-caps:\(look.smallCaps ? "small-caps" : "normal");" }
        if look.letterSpacing != plain.letterSpacing { css += "letter-spacing:\(points(look.letterSpacing));" }
        return css
    }

    /// Word 的突出显示颜色名 → 网页的颜色。
    public static let highlights: [String: String] = [
        "yellow": "#ffff00", "green": "#00ff00", "cyan": "#00ffff", "magenta": "#ff00ff", "blue": "#0000ff", "red": "#ff0000",
        "darkBlue": "#000080", "darkCyan": "#008080", "darkGreen": "#008000", "darkMagenta": "#800080", "darkRed": "#800000",
        "darkYellow": "#808000", "darkGray": "#808080", "lightGray": "#c0c0c0", "black": "#000000", "white": "#ffffff",
    ]

    /// 装了 Office 的机器上直接有原字体；没有的换成系统里样子最近的。先写西文字体，中文字它没有，自然落到后面的中文字体。
    private static func fontFamily(_ look: WordTextLook) -> String {
        var names: [String] = []
        for font in [look.latin, look.eastAsian].compactMap({ $0 }) {
            names.append(font)
            names += substitutes[font.lowercased().replacingOccurrences(of: " ", with: "")] ?? []
        }
        var seen: Set<String> = []
        let quoted = names.filter { seen.insert($0).inserted }.map { "'" + escaped($0.replacingOccurrences(of: "'", with: "")) + "'" }
        return (quoted + ["-apple-system", "'PingFang SC'", "sans-serif"]).joined(separator: ",")
    }

    private static let substitutes: [String: [String]] = [
        "calibri": ["Carlito", "Helvetica Neue"], "aptos": ["Helvetica Neue"], "cambria": ["Caladea", "Georgia"], "segoeui": ["Helvetica Neue"],
        "consolas": ["Menlo"], "symbol": ["Symbol"], "tahoma": ["Tahoma", "Helvetica Neue"],
        "宋体": ["SimSun", "Songti SC", "STSong"], "simsun": ["Songti SC", "STSong"], "nsimsun": ["Songti SC"], "新宋体": ["Songti SC"],
        "黑体": ["SimHei", "Heiti SC", "STHeiti"], "simhei": ["Heiti SC", "STHeiti"], "微软雅黑": ["Microsoft YaHei", "PingFang SC"], "microsoftyahei": ["PingFang SC"],
        "等线": ["DengXian", "PingFang SC"], "dengxian": ["PingFang SC"], "等线light": ["DengXian Light", "PingFang SC"], "dengxianlight": ["PingFang SC"],
        "楷体": ["KaiTi", "Kaiti SC", "STKaiti"], "kaiti": ["Kaiti SC", "STKaiti"], "楷体_gb2312": ["Kaiti SC", "STKaiti"], "kaiti_gb2312": ["Kaiti SC", "STKaiti"],
        "仿宋": ["FangSong", "STFangsong"], "fangsong": ["STFangsong"], "仿宋_gb2312": ["STFangsong"], "fangsong_gb2312": ["STFangsong"],
        "方正小标宋简体": ["Songti SC"], "華康明體": ["Songti TC"], "新細明體": ["PMingLiU", "Songti TC"], "pmingliu": ["Songti TC"], "microsoftjhenghei": ["PingFang TC"], "微軟正黑體": ["PingFang TC"],
        "msmincho": ["Hiragino Mincho ProN"], "ｍｓ明朝": ["Hiragino Mincho ProN"], "游明朝": ["YuMincho", "Hiragino Mincho ProN"],
        "msgothic": ["Hiragino Sans"], "ｍｓゴシック": ["Hiragino Sans"], "游ゴシック": ["YuGothic", "Hiragino Sans"], "malgungothic": ["Apple SD Gothic Neo"], "맑은고딕": ["Apple SD Gothic Neo"],
    ]

    static func escaped(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            // 界面拿 U+FEFF 当看不见的垫脚字，正文里真有的换成意思一样的另一个。
            case "\u{FEFF}": result += "\u{2060}"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

extension WordFile {
    /// 文本框里的段落：`paragraphs(in:)` 不进文本框。
    static func shownParagraphs(in box: MarkupElement) -> [MarkupElement] { box.elements.flatMap { $0.isParagraph ? [$0] : shownParagraphs(in: $0) } }
}
