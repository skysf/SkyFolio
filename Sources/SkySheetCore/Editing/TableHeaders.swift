import Foundation

/// 一个表格改了哪几列的名字（旧名字 → 新名字）。一次换完，两列互换名字也对。
public struct TableColumnRename: Equatable, Sendable {
    public let table: String
    let names: [String: String]

    /// 两边按位置对上；没有变的不记。
    public init(table: String, from old: [String], to new: [String]) {
        self.table = table
        names = Dictionary(zip(old, new).filter { ExactText($0) != ExactText($1) }.map { (ReferenceBinder.key($0), $1) },
                           uniquingKeysWith: { first, _ in first })
    }

    public var isEmpty: Bool { names.isEmpty }

    func newName(for column: String) -> String? { names[ReferenceBinder.key(column)] }
}

extension Workbook {
    /// 改了 Excel 表格的表头：部件里的列名、整本里引用这一列的公式一起改。表头格子和列名对不上，Excel 打开就说文件坏了要修复。
    /// 规矩和 Excel 一样：空着的补成 Column1，重名的后面加编号，数字、日期、公式都变成文字。
    mutating func followTableHeaders(since before: Workbook) {
        var renames: [TableColumnRename] = []
        for index in sheets.indices where !sheets[index].tables.isEmpty {
            guard let old = before.sheets.first(where: { $0.id == sheets[index].id }),
                  !SparseGrid<Cell>.sameStorage(old.cells.rows, sheets[index].cells.rows) else { continue }
            for position in sheets[index].tables.indices where sheets[index].tables[position].headerRows > 0 {
                let table = sheets[index].tables[position]
                var columns = table.columns
                for offset in columns.indices {
                    let address = CellAddress(row: table.range.start.row + table.headerRows - 1,
                                              column: table.range.start.column + offset)
                    guard table.range.contains(address) else { break }
                    let cell = sheets[index].cells[address]
                    if cell?.value == old.cells[address]?.value, cell?.formula == old.cells[address]?.formula { continue }
                    let others = Set(columns.enumerated().filter { $0.offset != offset }.map { ReferenceBinder.key($0.element) })
                    let name = Self.columnName(headerText(of: cell), at: offset, others: others)
                    columns[offset] = name
                    var header = cell ?? Cell()
                    header.value = .text(name)
                    header.formula = nil
                    sheets[index].cells[address] = header
                }
                let rename = TableColumnRename(table: table.name, from: table.columns, to: columns)
                guard !rename.isEmpty else { continue }
                sheets[index].tables[position].columns = columns
                renames.append(rename)
            }
        }
        guard !renames.isEmpty else { return }
        rewriteFormulas(where: { $0.contains("[") }) { formula, sheet, address in
            renames.reduce(formula) { text, rename in
                let inside = sheet.tables.first { $0.range.contains(address) }?.name
                return FormulaRewriter.renameTableColumns(in: text, rename, inside: inside)
            }
        }
    }

    private func headerText(of cell: Cell?) -> String {
        guard let cell else { return "" }
        if let formula = cell.formula { return "=" + formula.source }
        return ValueFormatter.format(cell.value, code: styles.formatCode(forStyle: cell.styleIndex), dateSystem: dateSystem).text
    }

    private static func columnName(_ text: String, at offset: Int, others: Set<String>) -> String {
        if !text.isEmpty, !others.contains(ReferenceBinder.key(text)) { return text }
        let base = text.isEmpty ? "Column" : text
        for number in (text.isEmpty ? offset + 1 : 2)... where !others.contains(ReferenceBinder.key(base + String(number))) {
            return base + String(number)
        }
        return text
    }

    /// 复制出来的 sheet 不带「表格」部件：指着原表里那些表格的引用换成副本自己的格子，和 Excel 的「转换为区域」一样。
    /// 照抄的话，副本里改了数据，公式算的还是原表。
    func convertingTablesToRanges(_ sheet: Sheet, at index: Int) -> Sheet {
        guard !sheet.tables.isEmpty else { return sheet }
        var result = sheet
        result.tables = []
        let binder = ReferenceBinder(self)
        let own = Set(sheet.tables.map { ReferenceBinder.key($0.name) })
        sheet.cells.forEach { address, cell in
            guard var formula = cell.formula else { return }
            let location = FormulaLocation(sheet: index, address: address)
            let rewritten = FormulaRewriter.rewriteTokens(in: formula.source) { kind, _ in
                let node: FormulaNode, thisRow: Bool
                switch kind {
                case .structured(let reference) where reference.table.map({ own.contains(ReferenceBinder.key($0)) }) ?? true:
                    node = .structured(reference)
                    thisRow = reference.sections == [.thisRow]
                case .name(let name) where own.contains(ReferenceBinder.key(name)):
                    node = .name(name)
                    thisRow = false
                default: return nil
                }
                guard case .reference(var plain)? = try? binder.bind(node, at: location) else { return nil }
                plain.sheet = nil
                if thisRow {
                    plain.start.rowAbsolute = false
                    plain.end?.rowAbsolute = false
                }
                return ReferenceShift.render(plain)
            }
            guard rewritten != formula.source else { return }
            formula.source = rewritten
            var changed = cell
            changed.formula = formula
            result.cells[address] = changed
        }
        return result
    }
}
