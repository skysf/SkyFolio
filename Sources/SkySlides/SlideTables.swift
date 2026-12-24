import Foundation
import SkyDocs
import SkyOPC

/// PPT 的表格。每一行都写满所有的格子，被合并掉的也在（标着 hMerge、vMerge），所以可以摊成一个方阵来加减行列，
/// 改完再照合并的区域把标记重写一遍。
struct SlideTable {
    struct Area: Equatable {
        var row: Int, column: Int, rows: Int, columns: Int
        func contains(_ r: Int, _ c: Int) -> Bool { (row..<(row + rows)).contains(r) && (column..<(column + columns)).contains(c) }
    }

    let element: MarkupElement
    private let names: SlideNames
    private(set) var rows: [MarkupElement]
    private(set) var cells: [[MarkupElement]]
    private(set) var widths: [Int]
    /// 原来的列（带着扩展标记），新加的是 nil。
    private var columns: [MarkupElement?]
    private(set) var areas: [Area] = []

    /// 每行格子数对不上网格的，不认。
    init?(_ element: MarkupElement, names: SlideNames) {
        self.element = element
        self.names = names
        rows = element.elements.filter { $0.namespace == .drawing && $0.local == "tr" }
        cells = rows.map { $0.elements.filter { $0.namespace == .drawing && $0.local == "tc" } }
        let grid = (element.find("tblGrid")?.elements ?? []).filter { $0.namespace == .drawing && $0.local == "gridCol" }
        columns = grid
        widths = grid.map { $0.integer("w", 0...51_206_400) ?? 0 }
        guard !rows.isEmpty, !widths.isEmpty, cells.allSatisfy({ $0.count == widths.count }) else { return nil }
        for (r, row) in cells.enumerated() {
            for (c, cell) in row.enumerated() where !Self.isMerged(cell) {
                let area = Area(row: r, column: c, rows: min(rows.count - r, cell.integer("rowSpan", 1...10_000) ?? 1), columns: min(widths.count - c, cell.integer("gridSpan", 1...10_000) ?? 1))
                if area.rows > 1 || area.columns > 1 { areas.append(area) }
            }
        }
    }

    static func isMerged(_ cell: MarkupElement) -> Bool { ["hMerge", "vMerge"].contains { cell[$0].map(SlideScene.isOn) ?? false } }

    static func table(in shape: MarkupElement) -> MarkupElement? {
        shape.local == "graphicFrame" ? shape.find("graphic")?.find("graphicData")?.find("tbl") : nil
    }

    func area(at row: Int, _ column: Int) -> Area? { areas.first { $0.contains(row, column) } }

    // MARK: - 加减行列

    /// 照着一格做一个空的：底色、边框、字的样子都一样。
    private func empty(like cell: MarkupElement) -> MarkupElement {
        let body = cell.find("txBody")
        var look: MarkupElement?, own: MarkupElement?
        if let first = body?.elements.first(where: SlideFile.isParagraph) {
            let content = SlideParagraph(first, names: names)
            (look, own) = (content.commonLook, content.properties)
        }
        var paragraph = SlideParagraph(names.a("p"), names: names)
        paragraph.setEnd(look)
        let text = names.a("txBody", [], [(body?.find("bodyPr") ?? names.a("bodyPr")).renewed(), names.a("lstStyle"), paragraph.rebuiltAsNew(properties: own?.renewed())])
        return names.a("tc", [], [text] + [cell.find("tcPr")?.renewed()].compactMap { $0 })
    }

    mutating func addRow(_ index: Int, like row: Int) {
        let new = widths.indices.map { empty(like: cells[row][$0]) }
        rows.insert(names.a("tr", [("h", rows[row]["h"] ?? "370840")]), at: index)
        cells.insert(new, at: index)
        for position in areas.indices {
            if areas[position].row < index, index < areas[position].row + areas[position].rows { areas[position].rows += 1 }
            else if areas[position].row >= index { areas[position].row += 1 }
        }
    }

    mutating func addColumn(_ index: Int, like column: Int) {
        for row in cells.indices { cells[row].insert(empty(like: cells[row][column]), at: index) }
        // 总宽不变，别的列按比例让一点。
        let total = widths.reduce(0, +)
        widths.insert(widths[column], at: index)
        columns.insert(nil, at: index)
        let wide = max(1, widths.reduce(0, +))
        if total > 0 { widths = widths.map { Int(Double($0) * Double(total) / Double(wide)) } }
        for position in areas.indices {
            if areas[position].column < index, index < areas[position].column + areas[position].columns { areas[position].columns += 1 }
            else if areas[position].column >= index { areas[position].column += 1 }
        }
    }

    mutating func removeRow(_ index: Int) {
        for position in areas.indices.reversed() {
            var area = areas[position]
            if area.row == index, area.rows > 1 {
                // 合并的格子从这一行开始：内容交给下一行，不能跟着丢了。
                cells[index + 1][area.column] = Self.taking(cells[index][area.column], into: cells[index + 1][area.column])
                area.rows -= 1
            } else if area.row == index { areas.remove(at: position); continue }
            else if area.row < index, index < area.row + area.rows { area.rows -= 1 }
            else if area.row > index { area.row -= 1 }
            areas[position] = area
        }
        rows.remove(at: index)
        cells.remove(at: index)
    }

    mutating func removeColumn(_ index: Int) {
        for position in areas.indices.reversed() {
            var area = areas[position]
            if area.column == index, area.columns > 1 {
                cells[area.row][index + 1] = Self.taking(cells[area.row][index], into: cells[area.row][index + 1])
                area.columns -= 1
            } else if area.column == index { areas.remove(at: position); continue }
            else if area.column < index, index < area.column + area.columns { area.columns -= 1 }
            else if area.column > index { area.column -= 1 }
            areas[position] = area
        }
        widths.remove(at: index)
        columns.remove(at: index)
        for row in cells.indices { cells[row].remove(at: index) }
    }

    private static func taking(_ from: MarkupElement, into cell: MarkupElement) -> MarkupElement { cell.with(children: from.children) }

    // MARK: - 拼回去

    func rebuilt() -> MarkupElement {
        let marks: Set = ["rowSpan", "gridSpan", "hMerge", "vMerge"]
        let grid = (element.find("tblGrid") ?? names.a("tblGrid")).with(children: zip(columns, widths).map { column, width in
            guard let column else { return .element(names.a("gridCol", [("w", String(width))])) }
            return .element(column.integer("w") == width ? column : column.setting("w", String(width)))
        })
        let new = rows.indices.map { r -> MarkupNode in
            let row = widths.indices.map { c -> MarkupElement in
                var cell: MarkupElement = cells[r][c].without(attributes: marks)
                guard let area = area(at: r, c), area.rows > 1 || area.columns > 1 else { return cell }
                // 每一格都写清楚自己跨几行几列、是不是被盖住的（ECMA-376 第 1 部分 21.1.3.18）。
                if c == area.column { if area.columns > 1 { cell = cell.setting("gridSpan", String(area.columns)) } } else { cell = cell.setting("hMerge", "1") }
                if r == area.row { if area.rows > 1 { cell = cell.setting("rowSpan", String(area.rows)) } } else { cell = cell.setting("vMerge", "1") }
                return cell
            }
            let others = rows[r].children.filter { $0.element.map { $0.local == "tc" && $0.namespace == .drawing } != true }
            return .element(rows[r].with(children: row.map { MarkupNode.element($0) } + others))
        }
        let kept = element.children.filter { !["tblGrid", "tr"].contains($0.element?.local ?? "") }
        return element.with(children: kept + [.element(grid)] + new)
    }
}

extension SlideFile {
    /// 这一段在哪张表的哪一格。
    private func tablePlace(of paragraph: Int) -> (place: Place, table: SlideTable, row: Int, column: Int)? {
        guard let place = place(of: paragraph), let index = place.path.lastIndex(where: { $0.namespace == .drawing && $0.local == "tbl" }), index + 2 < place.path.count,
              let names = SlideNames(draft.root(place.part)), let table = SlideTable(place.path[index], names: names),
              let row = table.rows.firstIndex(where: { $0 === place.path[index + 1] }), let column = table.cells[row].firstIndex(where: { $0 === place.path[index + 2] }) else { return nil }
        return (Place(part: place.part, path: Array(place.path[...index])), table, row, column)
    }

    private static func firstParagraph(_ cell: MarkupElement) -> Int? { paragraphs(in: cell).first?.id }

    public func cells(around paragraph: Int) -> (first: [Int], index: Int)? {
        guard let (_, table, row, column) = tablePlace(of: paragraph) else { return nil }
        let open = table.cells.flatMap { $0 }.filter { !SlideTable.isMerged($0) }
        guard let index = open.firstIndex(where: { $0 === table.cells[row][column] }) else { return nil }
        return (open.map { Self.firstParagraph($0) ?? 0 }, index)
    }

    @discardableResult
    public mutating func changeTable(at paragraph: Int, _ change: RichTableChange) throws -> RichPoint? {
        _ = try editable(paragraph)
        guard var (place, table, row, column) = tablePlace(of: paragraph) else { throw EditError.unsupportedPlace }
        let area = table.area(at: row, column) ?? .init(row: row, column: column, rows: 1, columns: 1)
        var target = (row: row, column: column)
        switch change {
        case .deleteTable: return try deleteTable(place)
        case .deleteRow where table.rows.count == 1, .deleteColumn where table.widths.count <= area.columns: return try deleteTable(place)
        case .addRow(let above):
            target = (above ? area.row : area.row + area.rows, 0)
            table.addRow(target.row, like: above ? area.row : area.row + area.rows - 1)
        case .addColumn(let before):
            target.column = before ? area.column : area.column + area.columns
            table.addColumn(target.column, like: before ? area.column : area.column + area.columns - 1)
        case .deleteRow:
            table.removeRow(row)
            target.row = min(row, table.rows.count - 1)
        case .deleteColumn:
            for _ in 0..<area.columns { table.removeColumn(area.column) }
            target.column = min(area.column, table.widths.count - 1)
        }
        replace(place, with: [.element(table.rebuilt())])
        try fitTable(place)
        // 落在被盖住的格子上就去盖住它的那一格。
        let owner = table.area(at: target.row, target.column).map { ($0.row, $0.column) } ?? (target.row, target.column)
        return Self.firstParagraph(table.cells[owner.0][owner.1]).map { RichPoint(paragraph: $0, offset: 0) }
    }

    private mutating func deleteTable(_ place: Place) throws -> RichPoint? {
        guard let shape = place.shape else { throw EditError.unsupportedPlace }
        try deleteShape(shape.id)
        return nil
    }

    /// 外框的大小跟着行高、列宽走。
    private mutating func fitTable(_ old: Place) throws {
        guard let shape = old.shape, let place = place(of: shape.id), let table = SlideTable.table(in: place.element), let transform = place.element.find("xfrm"), let size = transform.find("ext") else { return }
        let width = (table.find("tblGrid")?.elements ?? []).reduce(0) { $0 + ($1.integer("w", 0...51_206_400) ?? 0) }
        let height = table.elements.filter { $0.local == "tr" }.reduce(0) { $0 + ($1.integer("h", 0...51_206_400) ?? 0) }
        let new = size.setting("cx", String(width)).setting("cy", String(height))
        replace(Place(part: place.part, path: place.path + [transform, size]), with: [.element(new)])
    }

    // MARK: - AI 按行号列号改

    private func table(_ shape: Int) -> SlideTable? {
        guard let place = place(of: shape), let element = SlideTable.table(in: place.element), let names = SlideNames(draft.root(place.part)) else { return nil }
        return SlideTable(element, names: names)
    }

    public func rowElement(in table: Int, row: Int) -> Int? {
        guard let table = self.table(table), table.rows.indices.contains(row) else { return nil }
        return table.rows[row].id
    }

    public func cellParagraphs(in table: Int, row: Int, column: Int) -> [Int]? {
        guard let table = self.table(table), table.cells.indices.contains(row), table.cells[row].indices.contains(column), !SlideTable.isMerged(table.cells[row][column]) else { return nil }
        return Self.paragraphs(in: table.cells[row][column]).map(\.id)
    }

    @discardableResult
    public mutating func setCell(_ paragraphs: [Int], to text: String) throws -> [Int] {
        guard let first = paragraphs.first else { throw EditError.unsupportedPlace }
        if paragraphs.count > 1 { try deleteBlocks(Array(paragraphs.dropFirst())) }
        let lines = text.components(separatedBy: "\n").map { RichBlock.paragraph(.body, RichMarkdown.runs($0)) }
        try replaceParagraph(first, with: lines)
        return [first]
    }

    @discardableResult
    public mutating func insertRow(beside row: Int, above: Bool, cells: [String]) throws -> Int {
        // 就插在说的那一行旁边，和有没有竖着合并的格子无关（界面上的「加一行」是加在整个合并格子的外面）。
        guard let host = place(of: row)?.element, let anchor = host.elements.lazy.compactMap(Self.firstParagraph).first,
              case (let place, var table, let index, _)? = tablePlace(of: anchor) else { throw EditError.unsupportedPlace }
        _ = try editable(anchor)
        let new = above ? index : index + 1
        table.addRow(new, like: index)
        let targets = try zip(table.cells[new].indices, cells).compactMap { column, text -> ([Int], String)? in
            guard !text.isEmpty else { return nil }
            if let area = table.area(at: new, column), (area.row, area.column) != (new, column) { throw EditError.mergedCell(column) }
            return (Self.paragraphs(in: table.cells[new][column]).map(\.id), text)
        }
        let id = table.rows[new].id
        replace(place, with: [.element(table.rebuilt())])
        try fitTable(place)
        for (paragraphs, text) in targets { try setCell(paragraphs, to: text) }
        return id
    }

    public mutating func deleteRow(_ row: Int) throws {
        guard let element = place(of: row)?.element, let anchor = element.elements.lazy.compactMap(Self.firstParagraph).first else { throw EditError.unsupportedPlace }
        try changeTable(at: anchor, .deleteRow)
    }

    // MARK: - 新的

    /// 一张新表格的元素。样式用 PowerPoint 自带的「中度样式 2」，它的编号哪份文件里都认。
    static func newTable(_ rows: [[[RichRun]]], hasHeader: Bool, width: Int, names: SlideNames) -> MarkupElement {
        let columns = max(1, rows.map(\.count).max() ?? 1)
        let grid = names.a("tblGrid", [], (0..<columns).map { _ in names.a("gridCol", [("w", String(width / columns))]) })
        let properties = names.a("tblPr", (hasHeader ? [("firstRow", "1")] : []) + [("bandRow", "1")],
                                 [MarkupElement(names.drawing + "tableStyleId", .drawing, [], [.text("{5C22544A-7EE6-4342-B048-85BDC9FD1C3A}")])])
        let body = rows.map { row in
            names.a("tr", [("h", "370840")], (0..<columns).map { column in
                var paragraph = SlideParagraph(names.a("p"), names: names)
                for run in column < row.count ? row[column] : [] {
                    var look: MarkupElement?
                    if run.bold { look = (look ?? names.a("rPr")).setting("b", "1") }
                    if run.italic { look = (look ?? names.a("rPr")).setting("i", "1") }
                    paragraph.append(run.text, look: look)
                }
                return names.a("tc", [], [names.a("txBody", [], [names.a("bodyPr"), names.a("lstStyle"), paragraph.rebuiltAsNew(properties: nil)]), names.a("tcPr")])
            })
        }
        return names.a("tbl", [], [properties, grid] + body)
    }
}
