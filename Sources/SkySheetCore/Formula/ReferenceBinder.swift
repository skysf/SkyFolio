import Foundation

/// 公式里按名字写的引用（表格引用、定义的名称）换成普通的区域引用。排计算计划、单算一个公式时先过这一步，
/// 后面的依赖收集、求值、条件统计只认普通引用，不用各自再懂一遍名字。
struct ReferenceBinder {
    /// 公式指到哪几格，除了公式本身还由这几样定：它们变了，缓存的计算计划就不能接着用（RecalcCache）。
    struct Names: Equatable {
        let tables: [[SheetTable]]
        let defined: [DefinedName]

        init(_ workbook: Workbook) {
            tables = workbook.sheets.map(\.tables)
            defined = workbook.definedNames
        }
    }

    private let workbook: Workbook
    private let tables: [String: (sheet: Int, table: SheetTable)]
    private let names: [String: [DefinedName]]

    init(_ workbook: Workbook) {
        self.workbook = workbook
        var tables: [String: (sheet: Int, table: SheetTable)] = [:]
        for (index, sheet) in workbook.sheets.enumerated() {
            for table in sheet.tables { tables[Self.key(table.name)] = (index, table) }
        }
        self.tables = tables
        names = Dictionary(grouping: workbook.definedNames) { Self.key($0.name) }
    }

    /// 没有按名字写的引用时原样返回。认不出名字、或者名字的写法我们还算不了，抛出原因。
    func bind(_ node: FormulaNode, at location: FormulaLocation) throws(FormulaSupportReason) -> FormulaNode {
        guard Self.needsBinding(node) else { return node }
        return try bind(node, at: location, inside: [])
    }

    private static func needsBinding(_ node: FormulaNode) -> Bool {
        switch node {
        case .structured, .name, .dynamicRange: true
        case .negate(let operand), .unaryPlus(let operand), .percent(let operand): needsBinding(operand)
        case .binary(_, let left, let right): needsBinding(left) || needsBinding(right)
        case .call(_, let arguments): arguments.contains(where: needsBinding)
        case .number, .text, .bool, .error, .reference, .missing: false
        }
    }

    /// `inside`：正在展开哪几个名称，名称绕回自己时停下。
    private func bind(_ node: FormulaNode, at location: FormulaLocation,
                      inside: Set<String>) throws(FormulaSupportReason) -> FormulaNode {
        switch node {
        case .structured(let reference): return try area(of: reference, at: location)
        case .name(let name): return try resolve(name, at: location, inside: inside)
        case .negate(let operand): return .negate(try bind(operand, at: location, inside: inside))
        case .unaryPlus(let operand): return .unaryPlus(try bind(operand, at: location, inside: inside))
        case .percent(let operand): return .percent(try bind(operand, at: location, inside: inside))
        case .binary(let op, let left, let right):
            return .binary(op, try bind(left, at: location, inside: inside), try bind(right, at: location, inside: inside))
        case .dynamicRange(let left, let right):
            let first = try bind(left, at: location, inside: inside)
            let last = try bind(right, at: location, inside: inside)
            return spanning(first, last, on: location.sheet) ?? .dynamicRange(first, last)
        case .call(let name, let arguments):
            var bound: [FormulaNode] = []
            for argument in arguments { bound.append(try bind(argument, at: location, inside: inside)) }
            return .call(name, bound)
        case .number, .text, .bool, .error, .reference, .missing: return node
        }
    }

    // MARK: - 表格

    private func area(of reference: StructuredReference, at location: FormulaLocation) throws(FormulaSupportReason) -> FormulaNode {
        let sheet: Int, table: SheetTable
        if let name = reference.table {
            guard let found = tables[Self.key(name)] else { throw .unknownTable(name) }
            (sheet, table) = found
        } else {
            guard workbook.sheets.indices.contains(location.sheet),
                  let around = workbook.sheets[location.sheet].tables.first(where: { $0.range.contains(location.address) })
            else { throw .tableReferenceOutsideTable }
            (sheet, table) = (location.sheet, around)
        }
        func column(_ name: String) throws(FormulaSupportReason) -> Int {
            guard let index = table.column(named: name) else { throw .unknownTableColumn(table: table.name, column: name) }
            return index
        }
        var columns = table.range.start.column...table.range.end.column
        if let name = reference.firstColumn {
            let first = try column(name)
            let last = try reference.lastColumn.map { name throws(FormulaSupportReason) in try column(name) } ?? first
            columns = min(first, last)...max(first, last)
        }
        guard let rows = rows(of: reference.sections, in: table, at: location.address.row) else {
            // 不在数据行里用「这一行」是 #VALUE!；没有合计行、表头行的表格引用它们是 #REF!。Excel 也这样。
            return .error(reference.sections == [.thisRow] ? .value : .ref)
        }
        return node(sheet: sheet, CellRange(CellAddress(row: rows.lowerBound, column: columns.lowerBound),
                                            CellAddress(row: rows.upperBound, column: columns.upperBound)))
    }

    /// 几个部分合起来占哪几行。表格没有的部分（合计行、表头行）不算，一个都没有就是 nil。
    private func rows(of sections: [StructuredReference.Section], in table: SheetTable, at row: Int) -> ClosedRange<Int>? {
        let whole = table.range.start.row...table.range.end.row
        var found: [ClosedRange<Int>] = []
        for section in sections.isEmpty ? [.data] : sections {
            switch section {
            case .all: found.append(whole)
            case .headers where table.headerRows > 0:
                found.append(whole.lowerBound...(whole.lowerBound + table.headerRows - 1))
            case .totals where table.totalsRows > 0:
                found.append((whole.upperBound - table.totalsRows + 1)...whole.upperBound)
            case .data: if let data = table.dataRows { found.append(data) }
            case .thisRow: if table.dataRows?.contains(row) == true { found.append(row...row) }
            case .headers, .totals: break
            }
        }
        guard let first = found.map(\.lowerBound).min(), let last = found.map(\.upperBound).max() else { return nil }
        return first...last
    }

    // MARK: - 定义的名称

    /// 单写表格的名字就是它的数据行。名称先找只在这张 sheet 里有效的，再找整本的。
    private func resolve(_ name: String, at location: FormulaLocation,
                         inside: Set<String>) throws(FormulaSupportReason) -> FormulaNode {
        let key = Self.key(name)
        if tables[key] != nil {
            return try area(of: StructuredReference(table: name, sections: []), at: location)
        }
        let candidates = names[key] ?? []
        guard !inside.contains(key), inside.count < 16,
              let defined = candidates.first(where: { $0.sheetIndex == location.sheet })
                  ?? candidates.first(where: { $0.sheetIndex == nil }) else { throw .definedName(name) }
        let node: FormulaNode
        switch FormulaParseCache.shared.parse(defined.formula) {
        case .success(let parsed): node = parsed
        case .failure(let error): throw .syntax(error)
        }
        // 相对引用按公式所在的格子平移，很少见，Excel 界面里也不容易建出来：不猜。
        guard !Self.hasRelativeReference(node) else { throw .relativeDefinedName(name) }
        return try bind(node, at: location, inside: inside.union([key]))
    }

    private static func hasRelativeReference(_ node: FormulaNode) -> Bool {
        switch node {
        case .reference(let reference):
            return [reference.start, reference.end ?? reference.start].contains {
                ($0.row != nil && !$0.rowAbsolute) || ($0.column != nil && !$0.columnAbsolute)
            }
        case .negate(let operand), .unaryPlus(let operand), .percent(let operand): return hasRelativeReference(operand)
        case .binary(_, let left, let right), .dynamicRange(let left, let right):
            return hasRelativeReference(left) || hasRelativeReference(right)
        case .call(_, let arguments): return arguments.contains(where: hasRelativeReference)
        case .number, .text, .bool, .error, .missing, .name, .structured: return false
        }
    }

    // MARK: - 小工具

    /// `Table1[[#This Row],[Jan]]:Table1[[#This Row],[Dec]]`：两头都落到了格子上，合成把它们围起来的一块。
    private func spanning(_ first: FormulaNode, _ last: FormulaNode, on current: Int) -> FormulaNode? {
        guard case .reference(let left) = first, case .reference(let right) = last else { return nil }
        func index(_ reference: ReferenceToken) -> Int? {
            reference.sheet.map { workbook.sheetIndex(named: $0) } ?? current
        }
        guard let sheet = index(left), sheet == index(right) else { return nil }
        let a = left.range, b = right.range
        return node(sheet: sheet, CellRange(CellAddress(row: min(a.start.row, b.start.row), column: min(a.start.column, b.start.column)),
                                            CellAddress(row: max(a.end.row, b.end.row), column: max(a.end.column, b.end.column))))
    }

    private func node(sheet: Int, _ range: CellRange) -> FormulaNode {
        .reference(ReferenceToken(sheet: workbook.sheets[sheet].name, absolute: range))
    }

    static func key(_ name: String) -> String { name.folding(options: .caseInsensitive, locale: nil) }
}

extension ReferenceToken {
    /// 一块区域的绝对引用：`$A$1:$B$9`，单格 `$A$1`。
    init(sheet: String?, absolute range: CellRange) {
        func point(_ address: CellAddress) -> ReferencePoint {
            ReferencePoint(row: address.row, column: address.column, rowAbsolute: true, columnAbsolute: true)
        }
        self.init(sheet: sheet, start: point(range.start), end: range.start == range.end ? nil : point(range.end))
    }
}
