import Foundation
import SkyOPC

/// 按 AI 说的位置找到要改的地方：块编号、块里的一段原文、表格第几行第几列。
extension WordFile {
    /// 一块里的每一段（表格就是每一格里的）。
    public func wholeParagraphs(in block: Int) -> [RichSelection] {
        guard let element = place(of: block)?.element else { return [] }
        return Self.paragraphs(in: element).map { whole($0.id) }
    }

    /// 样式的说法 → 样式编号：body、title、heading1…heading6，或者文档里样式的名字。
    public mutating func style(_ name: String) throws -> String? {
        let plain = name.lowercased().filter { !$0.isWhitespace }
        if ["body", "normal", "bodytext"].contains(plain) { return nil }
        if plain.hasPrefix("heading"), let level = Int(plain.dropFirst(7)), (1...9).contains(level) { return try headingStyle(level) }
        guard let known = styleSheet.style(named: name)?.id else { throw EditError.unsupportedPlace }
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
        guard let first = paragraphs.first else { throw EditError.unsupportedPlace }
        if paragraphs.count > 1 { try deleteBlocks(Array(paragraphs.dropFirst())) }
        let lines = text.components(separatedBy: "\n").map(RichMarkdown.runs)
        try replaceParagraph(first, with: [.paragraph(.body, lines[0])])
        var last = first
        for line in lines.dropFirst() {
            last = try insertBreak(in: RichSelection(at: RichPoint(paragraph: last, offset: .max))).paragraph
            try replaceParagraph(last, with: [.paragraph(.body, line)])
        }
        return [first]
    }

    /// 在这一行（元素编号）的上面或下面加一行，填上 `cells`。返回新的一行。
    @discardableResult
    public mutating func insertRow(beside row: Int, above: Bool, cells: [String]) throws -> Int {
        guard let host = place(of: row)?.element, let anchor = Self.anchor(in: host),
              let added = try changeTable(at: anchor, .addRow(above: above)), let new = place(of: added.paragraph)?.path.last(where: { $0.local == "tr" }) else {
            throw EditError.unsupportedPlace
        }
        let targets = try cells.enumerated().compactMap { column, text -> ([Int], String)? in
            guard !text.isEmpty else { return nil }
            // 合并的格子盖着的那几列没有自己的内容：字没地方放，不能不声不响丢了。
            guard let cell = Self.cell(in: new, column: column), cell.child("tcPr")?.child("vMerge").map({ $0["val"] == "restart" }) ?? true else { throw EditError.mergedCell(column) }
            return (Self.paragraphs(in: cell).map(\.id), text)
        }
        for (paragraphs, text) in targets { _ = try setCell(paragraphs, to: text) }
        return new.id
    }

    public mutating func deleteRow(_ row: Int) throws {
        guard let element = place(of: row)?.element, let anchor = Self.anchor(in: element) else { throw EditError.unsupportedPlace }
        try changeTable(at: anchor, .deleteRow)
    }
}
