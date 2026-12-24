import Foundation
import SkyOPC

/// 按 AI 说的位置找到要改的地方：块编号、块里的一段原文、表格第几行第几列。
extension WordFile {
    /// 整段文字。
    public func whole(_ paragraph: Int) -> WordSelection {
        WordSelection(start: WordPoint(paragraph: paragraph, offset: 0), end: WordPoint(paragraph: paragraph, offset: text(of: paragraph)?.utf16.count ?? 0))
    }

    /// 一块里的每一段（表格就是每一格里的）。
    public func wholeParagraphs(in block: Int) -> [WordSelection] {
        guard let element = place(of: block)?.element else { return [] }
        return Self.paragraphs(in: element).map { whole($0.id) }
    }

    /// 一段原文在这一块里出现在哪几处。不跨段。
    public func matches(of text: String, in block: Int) -> [WordSelection] {
        guard !text.isEmpty, let element = place(of: block)?.element else { return [] }
        return Self.paragraphs(in: element).flatMap { paragraph -> [WordSelection] in
            let content = (self.text(of: paragraph.id) ?? "") as NSString
            var result: [WordSelection] = []
            var from = 0
            while from < content.length {
                let found = content.range(of: text, options: .literal, range: NSRange(location: from, length: content.length - from))
                guard found.location != NSNotFound else { break }
                result.append(WordSelection(start: WordPoint(paragraph: paragraph.id, offset: found.location), end: WordPoint(paragraph: paragraph.id, offset: NSMaxRange(found))))
                from = found.location + 1
            }
            return result
        }
    }

    /// 样式的说法 → 样式编号：body、title、heading1…heading6，或者文档里样式的名字。
    public mutating func style(_ name: String) throws -> String? {
        let plain = name.lowercased().filter { !$0.isWhitespace }
        if ["body", "normal", "bodytext"].contains(plain) { return nil }
        if plain.hasPrefix("heading"), let level = Int(plain.dropFirst(7)), (1...9).contains(level) { return try headingStyle(level) }
        guard let known = styleSheet.style(named: name)?.id else { throw WordEditError.unsupportedPlace }
        return known
    }

    // MARK: - 表格

    private func tableRows(_ table: Int) -> [MarkupElement] {
        guard let element = place(of: table)?.element, element.isTable else { return [] }
        return Self.shownRows(of: element)
    }

    private static func cell(in row: MarkupElement, column: Int) -> MarkupElement? {
        var start = row.child("trPr")?.child("gridBefore")?.integer("val", 0...256) ?? 0
        for cell in WordPage.cells(in: row) {
            if start == column { return cell }
            start += cell.child("tcPr")?.child("gridSpan")?.integer("val", 1...256) ?? 1
        }
        return nil
    }

    /// 一次要改好几处的（AI），先按原来的样子把每一处换成元素编号，再动手：前面删了一行、换了几个字，后面的也不会改错地方。
    public func rowElement(in table: Int, row: Int) -> Int? {
        let rows = tableRows(table)
        return rows.indices.contains(row) ? rows[row].id : nil
    }

    /// 从最外面到这个元素，一层层的编号。
    public func trail(to element: Int) -> [Int] { place(of: element)?.path.map(\.id) ?? [] }

    /// 这一行里直接属于它自己的一段（格子里可能还套着表格）。
    private static func anchor(in row: MarkupElement) -> Int? {
        WordPage.cells(in: row).lazy.compactMap { $0.elements.first(where: \.isParagraph)?.id }.first
    }

    /// 第几行第几列（从 0 数）那一格里的段落。落在合并格子的中间就是 nil。
    public func cellParagraphs(in table: Int, row: Int, column: Int) -> [Int]? {
        let rows = tableRows(table)
        guard rows.indices.contains(row), let cell = Self.cell(in: rows[row], column: column),
              cell.child("tcPr")?.child("vMerge").map({ $0["val"] == "restart" }) ?? true else { return nil }
        return Self.paragraphs(in: cell).map(\.id)
    }

    /// 换掉一格里的字，字的格式照旧；多行的一行一段。`paragraphs` 是 `cellParagraphs` 给的。
    public mutating func setCell(_ paragraphs: [Int], to text: String) throws -> [Int] {
        guard let first = paragraphs.first else { throw WordEditError.unsupportedPlace }
        if paragraphs.count > 1 { try deleteBlocks(Array(paragraphs.dropFirst())) }
        let lines = text.components(separatedBy: "\n").map(WordMarkdown.runs)
        try replaceParagraph(first, with: [.paragraph(.body, lines[0])])
        var last = first
        for line in lines.dropFirst() {
            last = try insertBreak(in: WordSelection(at: WordPoint(paragraph: last, offset: .max))).paragraph
            try replaceParagraph(last, with: [.paragraph(.body, line)])
        }
        return [first]
    }

    /// 在这一行（元素编号）的上面或下面加一行，填上 `cells`。返回新的一行。
    @discardableResult
    public mutating func insertRow(beside row: Int, above: Bool, cells: [String]) throws -> Int {
        guard let host = place(of: row)?.element, let anchor = Self.anchor(in: host),
              let added = try changeTable(at: anchor, .addRow(above: above)), let new = place(of: added.paragraph)?.path.last(where: { $0.local == "tr" }) else {
            throw WordEditError.unsupportedPlace
        }
        let targets = cells.enumerated().compactMap { column, text -> ([Int], String)? in
            // 竖着合并的格子伸进这一行的那几列没有自己的内容，跳过。
            guard !text.isEmpty, let cell = Self.cell(in: new, column: column),
                  cell.child("tcPr")?.child("vMerge").map({ $0["val"] == "restart" }) ?? true else { return nil }
            return (Self.paragraphs(in: cell).map(\.id), text)
        }
        for (paragraphs, text) in targets { _ = try setCell(paragraphs, to: text) }
        return new.id
    }

    public mutating func deleteRow(_ row: Int) throws {
        guard let element = place(of: row)?.element, let anchor = Self.anchor(in: element) else { throw WordEditError.unsupportedPlace }
        try changeTable(at: anchor, .deleteRow)
    }
}

extension WordEditSession {
    /// 这个元素画在页面上的哪一块里（最外面的段落或表格）。
    public func shownBlock(of element: Int) -> Int? {
        guard let place = file.place(of: element) else { return nil }
        return place.path.first { $0.isTable || $0.isParagraph }?.id
    }

    /// 页面上两块谁在前。
    public func precedes(_ first: Int, _ second: Int) -> Bool {
        guard let a = file.place(of: first), let b = file.place(of: second) else { return first < second }
        guard let level = zip(a.path, b.path).enumerated().first(where: { $0.element.0 !== $0.element.1 })?.offset, level > 0 else { return a.part < b.part }
        return a.path[level - 1].elements.first { $0 === a.path[level] || $0 === b.path[level] } === a.path[level]
    }

    /// AI 那边叫它什么（b12、t1）。
    public func blockName(_ element: Int) -> String? {
        file.place(of: element)?.path.lazy.compactMap { self.names.name(of: $0.id) }.first
    }

    /// 从这一段到那一段，经过了哪几块。
    public func blockNames(from start: Int, to end: Int) -> [String] {
        let selection = WordSelection(start: WordPoint(paragraph: start, offset: 0), end: WordPoint(paragraph: end, offset: 0))
        var result: [String] = []
        for (paragraph, _, _) in (try? file.spans(of: selection)) ?? [] {
            if let name = blockName(paragraph.id), result.last != name { result.append(name) }
        }
        return result
    }

    /// AI 说的编号在页面上是哪一块；图片在它所在的那一段。
    public func shownBlock(named name: String) -> Int? {
        guard let element = names.element(named: name) else { return nil }
        if let shown = shownBlock(of: element) { return shown }
        for story in file.stories {
            guard let path = file.trees[story.part]?.root.path(to: element) else { continue }
            return path.first { $0.isTable || $0.isParagraph }?.id
        }
        return nil
    }
}
