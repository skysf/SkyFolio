import Foundation
import SkyOPC

public enum WordTableChange: Equatable, Sendable {
    case addRow(above: Bool), addColumn(before: Bool), deleteRow, deleteColumn, deleteTable
}

/// 加减行列。合并过的格子跟着变宽变窄，不拆开；算不清网格的不规则表格不动它。
extension WordFile {
    private struct Cell {
        let element: MarkupElement
        let start: Int
        let span: Int
        var end: Int { start + span }
        var isContinuation: Bool { element.child("tcPr")?.child("vMerge").map { ($0["val"] ?? "continue") == "continue" } ?? false }
        var startsMerge: Bool { element.child("tcPr")?.child("vMerge")?["val"] == "restart" }
    }

    /// 光标在哪张表的哪一格。
    private func tableCell(at paragraph: Int) -> (part: String, table: [MarkupElement], row: MarkupElement, cell: MarkupElement)? {
        guard let place = place(of: paragraph), let cell = place.path.lastIndex(where: { $0.local == "tc" }),
              let table = place.path[..<cell].lastIndex(where: \.isTable), cell == table + 2, place.path[table + 1].local == "tr" else { return nil }
        return (place.part, Array(place.path[...table]), place.path[table + 1], place.path[cell])
    }

    public func isInTable(_ paragraph: Int) -> Bool { tableCell(at: paragraph) != nil }

    private static func rows(of table: MarkupElement) -> [MarkupElement] { table.elements.filter { $0.namespace == .word && $0.local == "tr" } }

    /// 界面上看得见的行：套在内容控件、别人插入的修订里的也算，修订里已经删掉的不算。读给 AI 的（WordTables）、画的、按行号改的
    /// 都用这一份，行号才对得上。
    static func shownRows(of element: MarkupElement) -> [MarkupElement] {
        element.elements.flatMap { row -> [MarkupElement] in
            guard row.namespace == .word else { return [] }
            if row.local == "tr" { return row.child("trPr")?.child("del") == nil ? [row] : [] }
            return ["sdt", "sdtContent", "customXml", "ins", "moveTo"].contains(row.local) ? shownRows(of: row) : []
        }
    }

    private static func gap(_ row: MarkupElement, _ name: String) -> Int { row.child("trPr")?.child(name)?.integer("val", 0...256) ?? 0 }

    private static func cells(of row: MarkupElement) throws -> [Cell] {
        var column = gap(row, "gridBefore")
        var result: [Cell] = []
        for element in row.elements where element.namespace == .word {
            // 整格套在内容控件里的，挪不准位置。
            if element.local == "sdt" || element.local == "customXml" { throw WordEditError.unsupportedPlace }
            guard element.local == "tc" else { continue }
            let span = element.child("tcPr")?.child("gridSpan")?.integer("val", 1...257) ?? 1
            guard span <= 256 else { throw WordEditError.unsupportedPlace }
            result.append(Cell(element: element, start: column, span: span))
            column += span
        }
        return result
    }

    @discardableResult
    public mutating func changeTable(at paragraph: Int, _ change: WordTableChange) throws -> WordPoint? {
        _ = try editable(paragraph)
        guard let (part, path, row, cell) = tableCell(at: paragraph), let table = path.last, let names = names(in: part) else { throw WordEditError.unsupportedPlace }
        if change != .deleteTable {
            // 有的行套在内容控件里、有的行是修订里删掉还没定的：数不准有几行，行列都不动。
            guard Self.shownRows(of: table).count == Self.rows(of: table).count else { throw WordEditError.unsupportedPlace }
        }
        switch change {
        case .deleteTable: try Self.requireRemovable(table)
        case .deleteRow: try Self.requireRemovable(row)
        case .deleteColumn: for row in Self.rows(of: table) { try Self.requireRemovable(row) }
        case .addRow, .addColumn: break
        }
        let new: MarkupElement?
        switch change {
        case .deleteTable: new = nil
        case .addRow(let above): new = try Self.addingRow(to: table, beside: row, above: above, names: names)
        case .deleteRow: new = try Self.removingRow(row, from: table, names: names)
        case .addColumn(let before):
            guard let place = try Self.cells(of: row).first(where: { $0.element === cell }) else { throw WordEditError.unsupportedPlace }
            new = try Self.addingColumn(to: table, at: before ? place.start : place.end, like: before ? place.start : place.end - 1, names: names)
        case .deleteColumn:
            guard let place = try Self.cells(of: row).first(where: { $0.element === cell }) else { throw WordEditError.unsupportedPlace }
            new = try Self.removingColumns(place.start..<place.end, from: table, names: names)
        }
        guard let new else {
            let next = nextParagraph(after: table, in: part)
            try deleteBlocks([table.id])
            return next.flatMap { place(of: $0) != nil ? WordPoint(paragraph: $0, offset: 0) : nil }
        }
        replace(Place(part: part, path: path), with: [.element(new)])
        // 新加的行（列）里挨着的那一格；删掉的，光标去还在的那一格。
        let paragraphs = Self.paragraphs(in: new)
        if case .addRow = change, let added = Self.rows(of: new).first(where: { candidate in !Self.rows(of: table).contains { $0.id == candidate.id } }),
           let first = Self.paragraphs(in: added).first { return WordPoint(paragraph: first.id, offset: 0) }
        if place(of: paragraph) != nil { return WordPoint(paragraph: paragraph, offset: 0) }
        return paragraphs.first.map { WordPoint(paragraph: $0.id, offset: 0) }
    }

    private func nextParagraph(after table: MarkupElement, in part: String) -> Int? {
        guard let root = trees[part]?.root else { return nil }
        let inside = Set(Self.paragraphs(in: table).map(\.id))
        let all = Self.paragraphs(in: root).map(\.id)
        guard let last = all.lastIndex(where: inside.contains) else { return nil }
        return last + 1 < all.count ? all[last + 1] : all.first.flatMap { inside.contains($0) ? nil : all[all.firstIndex(where: inside.contains)! - 1] }
    }

    /// 空的一格，样子照着 `cell`：底色、边框、宽度、里面字的格式。
    private static func emptyCell(like cell: MarkupElement, dropping: [String], names: WordNames) -> MarkupElement {
        var properties = cell.child("tcPr")
        for name in dropping + ["cellIns", "cellDel", "cellMerge", "tcPrChange"] { properties = properties?.replacingProperty(name, with: nil, order: WordOrder.cell) }
        var own: MarkupElement?
        if let paragraph = paragraphs(in: cell).first {
            let content = WordParagraph(paragraph, names: names)
            own = content.properties
            for name in ["sectPr", "pPrChange", "numPr"] { own = own?.replacingProperty(name, with: nil, order: WordOrder.paragraph) }
            let look = (content.items.first { $0.kind == .text }?.run?.child("rPr") ?? content.properties?.child("rPr"))?.withoutRevisions()
            let mark = look.map { names.make("rPr", [], $0.children) }
            if let mark { own = (own ?? names.make("pPr")).replacingProperty("rPr", with: mark, order: WordOrder.paragraph) }
        }
        let empty = names.node("p", [], own.map { [.element($0)] } ?? [])
        return names.make("tc", [], (properties.map { [.element($0)] } ?? []) + [empty])
    }

    private static func addingRow(to table: MarkupElement, beside row: MarkupElement, above: Bool, names: WordNames) throws -> MarkupElement {
        let rows = rows(of: table)
        guard let index = rows.firstIndex(where: { $0 === row }) else { throw WordEditError.unsupportedPlace }
        let below = !above && index + 1 < rows.count ? try cells(of: rows[index + 1]) : []
        let new = try cells(of: row).map { cell -> MarkupNode in
            // 正好插在一个竖着合并的格子中间：新的一格也是它的一部分，不然合并就断成两截了。
            let isInside = above ? cell.isContinuation : below.contains { $0.start == cell.start && $0.span == cell.span && $0.isContinuation }
            var element = emptyCell(like: cell.element, dropping: isInside ? [] : ["vMerge"], names: names)
            if isInside, let properties = element.child("tcPr") {
                let merged = properties.replacingProperty("vMerge", with: names.make("vMerge"), order: WordOrder.cell)
                element = element.with(children: element.children.map { $0.element === properties ? .element(merged) : $0 })
            }
            return .element(element)
        }
        let kept = (row.child("trPr")?.children ?? []).filter { !["tblHeader", "ins", "del", "trPrChange", "cnfStyle"].contains($0.element?.local ?? "") }
        let added = names.make("tr", [], (kept.isEmpty ? [] : [names.node("trPr", [], kept)]) + new)
        var children = table.children
        guard let position = children.firstIndex(where: { $0.element === row }) else { throw WordEditError.unsupportedPlace }
        children.insert(.element(added), at: above ? position : position + 1)
        return table.with(children: children)
    }

    /// 删光了返回 nil。
    private static func removingRow(_ row: MarkupElement, from table: MarkupElement, names: WordNames) throws -> MarkupElement? {
        let rows = rows(of: table)
        guard rows.count > 1 else { return nil }
        guard let index = rows.firstIndex(where: { $0 === row }) else { throw WordEditError.unsupportedPlace }
        var children = table.children
        if index + 1 < rows.count {
            // 竖着合并的格子从这一行开始：内容和「开头」的身份交给下一行，不能跟着这一行丢了。
            let next = rows[index + 1]
            var moved = next
            for cell in try cells(of: row) where cell.startsMerge {
                guard let heir = try cells(of: next).first(where: { $0.start == cell.start && $0.isContinuation }), let properties = heir.element.child("tcPr") else { continue }
                let head = properties.replacingProperty("vMerge", with: names.value("vMerge", "restart"), order: WordOrder.cell)
                let content = cell.element.children.filter { $0.element?.local != "tcPr" }
                moved = moved.with(children: moved.children.map { $0.element === heir.element ? .element(heir.element.with(children: [.element(head)] + content)) : $0 })
            }
            children = children.map { $0.element === next ? .element(moved) : $0 }
        }
        children.removeAll { $0.element === row }
        return table.with(children: children)
    }

    private static func grid(of table: MarkupElement) -> [Int] {
        table.child("tblGrid")?.elements.filter { $0.local == "gridCol" }.map { $0.integer("w", 0...100_000) ?? 0 } ?? []
    }

    private static func resized(_ cell: MarkupElement, span: Int, width: Int?, names: WordNames) -> MarkupElement {
        var properties = cell.child("tcPr") ?? names.make("tcPr")
        properties = properties.replacingProperty("gridSpan", with: span > 1 ? names.value("gridSpan", String(span)) : nil, order: WordOrder.cell)
        if let width, let old = properties.child("tcW"), old["type"] != "pct", old["type"] != "auto" {
            properties = properties.replacingProperty("tcW", with: names.make("tcW", [("w", String(width)), ("type", "dxa")]), order: WordOrder.cell)
        }
        return cell.with(children: [.element(properties)] + cell.children.filter { $0.element?.local != "tcPr" })
    }

    /// 换掉网格，再把每一格的宽度按新网格写一遍。
    private static func relaid(_ table: MarkupElement, rows: [MarkupElement: MarkupElement?], grid: [Int], names: WordNames) throws -> MarkupElement {
        var children: [MarkupNode] = []
        for node in table.children {
            guard let element = node.element, element.namespace == .word else { children.append(node); continue }
            if element.local == "tblGrid" {
                children.append(names.node("tblGrid", [], grid.map { names.node("gridCol", [("w", String($0))]) }))
            } else if element.local == "tr" {
                guard let row = rows[element] ?? element else { continue }
                var result = row
                for cell in try cells(of: row) where cell.end <= grid.count {
                    let new = resized(cell.element, span: cell.span, width: grid[cell.start..<cell.end].reduce(0, +), names: names)
                    result = result.with(children: result.children.map { $0.element === cell.element ? .element(new) : $0 })
                }
                children.append(.element(result))
            } else {
                children.append(node)
            }
        }
        return table.with(children: children)
    }

    private static func gapped(_ row: MarkupElement, _ name: String, _ value: Int, names: WordNames) -> MarkupElement {
        guard let properties = row.child("trPr") else { return row }
        let new = properties.replacingProperty(name, with: value > 0 ? names.value(name, String(value)) : nil, order: [])
        return row.with(children: row.children.map { $0.element === properties ? .element(new) : $0 })
    }

    /// 在第 `column` 条竖线处加一列，宽度照着第 `like` 列。总宽不变，别的列按比例让一点。
    private static func addingColumn(to table: MarkupElement, at column: Int, like: Int, names: WordNames) throws -> MarkupElement {
        let old = grid(of: table)
        let rows = rows(of: table)
        guard old.count < 63, try rows.allSatisfy({ try (cells(of: $0).last?.end ?? 0) + gap($0, "gridAfter") <= old.count }), old.indices.contains(like) else {
            throw WordEditError.unsupportedPlace
        }
        var changed: [MarkupElement: MarkupElement?] = [:]
        for row in rows {
            let cells = try cells(of: row)
            let before = gap(row, "gridBefore")
            if column < before || (column == before && before > 0) {
                changed[row] = gapped(row, "gridBefore", before + 1, names: names)
            } else if let wide = cells.first(where: { $0.start < column && column < $0.end }) {
                let new = resized(wide.element, span: wide.span + 1, width: nil, names: names)
                changed[row] = row.with(children: row.children.map { $0.element === wide.element ? .element(new) : $0 })
            } else if let neighbour = cells.first(where: { $0.end == column }) ?? cells.first(where: { $0.start == column }) {
                let new = emptyCell(like: neighbour.element, dropping: ["vMerge", "gridSpan"], names: names)
                var children = row.children
                guard let index = children.firstIndex(where: { $0.element === neighbour.element }) else { throw WordEditError.unsupportedPlace }
                children.insert(.element(new), at: neighbour.end == column ? index + 1 : index)
                changed[row] = row.with(children: children)
            } else {
                changed[row] = gapped(row, "gridAfter", gap(row, "gridAfter") + 1, names: names)
            }
        }
        var grid = old
        grid.insert(old[like], at: column)
        let total = old.reduce(0, +), wide = max(1, grid.reduce(0, +))
        if total > 0 { grid = grid.map { max(1, $0 * total / wide) } }
        return try relaid(table, rows: changed, grid: grid, names: names)
    }

    private static func removingColumns(_ columns: Range<Int>, from table: MarkupElement, names: WordNames) throws -> MarkupElement? {
        var grid = grid(of: table)
        guard columns.upperBound <= grid.count else { throw WordEditError.unsupportedPlace }
        guard columns.count < grid.count else { return nil }
        var changed: [MarkupElement: MarkupElement?] = [:]
        for row in rows(of: table) {
            var children = row.children
            for cell in try cells(of: row) {
                let overlap = max(0, min(cell.end, columns.upperBound) - max(cell.start, columns.lowerBound))
                guard overlap > 0, let index = children.firstIndex(where: { $0.element === cell.element }) else { continue }
                if overlap == cell.span { children.remove(at: index) }
                else { children[index] = .element(resized(cell.element, span: cell.span - overlap, width: nil, names: names)) }
            }
            var new = row.with(children: children)
            let before = gap(row, "gridBefore"), after = gap(row, "gridAfter")
            let width = grid.count
            if before > 0 { new = gapped(new, "gridBefore", before - max(0, min(before, columns.upperBound) - columns.lowerBound), names: names) }
            if after > 0 { new = gapped(new, "gridAfter", after - max(0, columns.upperBound - max(width - after, columns.lowerBound)), names: names) }
            // 一行的格子全在删掉的列里：这一行也没了。
            changed[row] = .some(new.elements.contains { $0.local == "tc" } ? new : nil)
        }
        grid.removeSubrange(columns)
        let result = try relaid(table, rows: changed, grid: grid, names: names)
        return rows(of: result).isEmpty ? nil : result
    }
}

extension MarkupElement: Hashable {
    /// 是不是同一个对象：改表格时按「这一行」找它的新样子。
    public static func == (lhs: MarkupElement, rhs: MarkupElement) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
