import Foundation

/// 查找函数。只返回单个值（不做动态数组的「溢出」）。
enum LookupFunctions {
    static let all: [FunctionSpec] = [
        FunctionSpec("VLOOKUP", 3...4, verticalLookup),
        FunctionSpec("HLOOKUP", 3...4, horizontalLookup),
        FunctionSpec("MATCH", 2...3, match),
        FunctionSpec("INDEX", 2...3, returningReference: index, returnsArray: indexReturnsArray),
        FunctionSpec("XLOOKUP", 3...6, xlookup, returnsArray: xlookupReturnsArray),
        FunctionSpec("ROW", 0...1, row),
        FunctionSpec("COLUMN", 0...1, column),
        FunctionSpec("ROWS", 1...1, rows),
        FunctionSpec("COLUMNS", 1...1, columns),
    ]

    private static func indexReturnsArray(_ arguments: [FormulaNode]) -> Bool {
        // INDEX 的标量分支本来就能返回一个值；只诊断引用上明确写出的整行或整列。
        guard case .reference = arguments[0] else { return false }
        return arguments.dropFirst().contains(where: isLiteralZero)
    }

    private static func isLiteralZero(_ node: FormulaNode) -> Bool {
        switch node {
        case .number(let value): value == 0
        case .unaryPlus(let operand), .negate(let operand): isLiteralZero(operand)
        default: false
        }
    }

    private static func xlookupReturnsArray(_ arguments: [FormulaNode]) -> Bool {
        guard case .reference(let lookup) = arguments[1], case .reference(let result) = arguments[2] else { return false }
        let keys = lookup.range, values = result.range
        // 查找轴长度必须吻合，另一轴有多格才是数组返回。查找轴不合仍由求值报告普通错误。
        return (keys.columnCount == 1 && keys.rowCount == values.rowCount && values.columnCount > 1)
            || (keys.rowCount == 1 && keys.columnCount == values.columnCount && values.rowCount > 1)
    }

    /// ROW([引用])：引用（不给就是公式所在的格子）是第几行。区域取左上角那一行（不做数组）。
    /// 2026-10-09 和 Claude Code 端到端时它要用 =ROW(Loan!A5) 标出数据来自哪一行，补上的。
    private static func row(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        guard arguments.count > 0, !arguments.isOmitted(0) else {
            return .number(Decimal(arguments.context.currentCell.row + 1))
        }
        guard let area = arguments.area(0) else { throw CellError.value }
        return .number(Decimal(area.range.start.row + 1))
    }

    /// COLUMN([引用])：第几列（A 是 1）。
    private static func column(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        guard arguments.count > 0, !arguments.isOmitted(0) else {
            return .number(Decimal(arguments.context.currentCell.column + 1))
        }
        guard let area = arguments.area(0) else { throw CellError.value }
        return .number(Decimal(area.range.start.column + 1))
    }

    /// ROWS(区域)、COLUMNS(区域)：有几行、几列。单个值算 1。
    private static func rows(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .number(Decimal(arguments.area(0)?.range.rowCount ?? 1))
    }

    private static func columns(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .number(Decimal(arguments.area(0)?.range.columnCount ?? 1))
    }

    private static func verticalLookup(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        try tableLookup(arguments, vertical: true)
    }

    private static func horizontalLookup(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        try tableLookup(arguments, vertical: false)
    }

    /// 只读查找的一行或一列。返回格即使在已用范围之外，只要还在引用里就应该算空格子。
    private static func tableLookup(_ arguments: FunctionArguments, vertical: Bool) throws(CellError) -> CellValue {
        let target = try lookupValue(arguments, 0)
        let table = arguments.area(1)
        let single = table == nil ? try lookupValue(arguments, 1) : .empty
        let requested = try arguments.number(2)
        let resultCount = table.map { vertical ? $0.range.columnCount : $0.range.rowCount } ?? 1
        guard requested >= 1 else { throw CellError.value }
        guard let offset = DecimalMath.int(requested), offset <= resultCount else { throw CellError.ref }
        let approximate = arguments.count == 3 ? true : try Coercion.bool(arguments.scalar(3))

        let keys: [CellValue]
        let header: [(address: CellAddress, value: CellValue)]
        if let table {
            let (start, end) = (table.range.start, table.range.end)
            let last = vertical ? CellAddress(row: end.row, column: start.column) : CellAddress(row: start.row, column: end.column)
            header = arguments.context.entries(in: Area(sheet: table.sheet, range: CellRange(start, last)))
            keys = header.map(\.value)
        } else {
            header = []
            keys = [single]
        }
        let found = approximate
            ? lastNotGreater(target, in: keys)
            : exactIndex(of: target, in: keys, wildcards: true)
        guard let found else { throw CellError.na }
        guard let table else { return single }
        let key = header[found].address
        let result = vertical ? CellAddress(row: key.row, column: key.column + offset - 1)
                              : CellAddress(row: key.row + offset - 1, column: key.column)
        let value = arguments.context.value(sheet: table.sheet, at: result)
        return value == .empty ? .number(0) : value
    }

    /// MATCH(值, 一行或一列, [方式=1])：1 不超过它的最后一个（从小到大排好），0 精确，-1 不小于它的最后一个（从大到小排好）。
    /// 返回从 1 数起的位置。
    private static func match(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let target = try lookupValue(arguments, 0)
        let list = try arguments.grid(1)
        guard list.isVector else { throw CellError.na }
        let found: Int? = switch try arguments.integer(2, default: 1) {
        case 0: exactIndex(of: target, in: list.values, wildcards: true)
        case let mode where mode > 0: lastNotGreater(target, in: list.values)
        default: lastNotLess(target, in: list.values)
        }
        guard let found else { throw CellError.na }
        return .number(Decimal(found + 1))
    }

    /// INDEX(区域, 行, [列])。只有一行的区域，INDEX(区域, n) 的 n 是列号。
    /// 行或列给 0（取整行整列）要返回数组，第一版不支持，报 #VALUE!。
    private static func index(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let row = try arguments.integer(1)
        let column = arguments.isOmitted(2) ? nil : try arguments.integer(2)
        guard let area = arguments.area(0) else {
            guard row <= 1, (column ?? 1) <= 1 else { throw CellError.ref }
            return .value(arguments.scalar(0))
        }
        let address = try indexCell(in: area.range, row: row, column: column)
        return .area(Area(sheet: area.sheet, range: CellRange(address)))
    }

    /// 静态依赖收集和求值共用坐标规则，避免对单行区域、省略列号的解释不一致。
    static func indexCell(in range: CellRange, row requestedRow: Int, column requestedColumn: Int?) throws(CellError) -> CellAddress {
        var row = requestedRow
        var column = requestedColumn ?? 1
        if requestedColumn == nil {
            if range.rowCount == 1 {
                (row, column) = (1, row)
            } else if range.columnCount > 1 {
                throw CellError.value
            }
        }
        guard row >= 1, column >= 1 else { throw CellError.value }
        guard row <= range.rowCount, column <= range.columnCount else { throw CellError.ref }
        return CellAddress(row: range.start.row + row - 1, column: range.start.column + column - 1)
    }

    /// XLOOKUP(值, 查找的一行或一列, 返回的区域, [找不到时], [匹配方式=0], [搜索方式=1])。
    /// 匹配方式：0 精确，-1 精确或下一个较小的，1 精确或下一个较大的，2 通配符。搜索方式：1 从头，-1 从尾（2、-2 当 1、-1）。
    private static func xlookup(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let target = try lookupValue(arguments, 0)
        try arguments.requireSameShape(1, 2)
        let keys = try arguments.grid(1)
        guard keys.isVector else { throw CellError.value }
        let results = try arguments.grid(2, shapedLike: keys)
        let mode = try arguments.integer(4, default: 0)
        let fromEnd = try arguments.integer(5, default: 1) < 0
        var order = Array(keys.values.indices)
        if fromEnd { order.reverse() }
        let ordered = order.map { keys.values[$0] }

        var found = exactIndex(of: target, in: ordered, wildcards: mode == 2)
        if found == nil, mode == 1 || mode == -1 {
            found = nearest(target, in: ordered, larger: mode == 1)
        }
        guard let found else {
            if arguments.count > 3, !arguments.isOmitted(3) { return arguments.scalar(3) }
            throw CellError.na
        }
        return results.values[order[found]]
    }

    // MARK: - 共用的部分

    private static func lookupValue(_ arguments: FunctionArguments, _ index: Int) throws(CellError) -> CellValue {
        let value = arguments.scalar(index)
        if case .error(let error) = value { throw error }
        return value
    }

    /// 精确匹配：数字按值，文字不分大小写（`wildcards` 时认 * ? ~），逻辑值按值。空格子不匹配任何东西。
    static func exactIndex(of target: CellValue, in list: [CellValue], wildcards: Bool) -> Int? {
        if case .text(let pattern) = target, wildcards, pattern.contains(where: { "*?~".contains($0) }) {
            return list.firstIndex { value in
                if case .text(let text) = value { return Wildcard.matches(text, pattern: pattern) }
                return false
            }
        }
        return list.firstIndex { sameType($0, target) && Operators.compare($0, target) == .orderedSame }
    }

    /// 从小到大排好的列表里，不超过 target 的最后一个（同类型才比）。碰到比它大的就停：和 Excel 在排好的数据上结果一样。
    static func lastNotGreater(_ target: CellValue, in list: [CellValue]) -> Int? {
        var found: Int?
        for (index, value) in list.enumerated() where sameType(value, target) {
            guard Operators.compare(value, target) != .orderedDescending else { break }
            found = index
        }
        return found
    }

    /// 从大到小排好的列表里，不小于 target 的最后一个。
    static func lastNotLess(_ target: CellValue, in list: [CellValue]) -> Int? {
        var found: Int?
        for (index, value) in list.enumerated() where sameType(value, target) {
            guard Operators.compare(value, target) != .orderedAscending else { break }
            found = index
        }
        return found
    }

    /// 不要求排好序：比 target 大的里面最小的（`larger`），或者比它小的里面最大的。
    private static func nearest(_ target: CellValue, in list: [CellValue], larger: Bool) -> Int? {
        var best: Int?
        for (index, value) in list.enumerated() where sameType(value, target) {
            let side = Operators.compare(value, target)
            guard side == (larger ? .orderedDescending : .orderedAscending) else { continue }
            if let current = best {
                let better = Operators.compare(value, list[current]) == (larger ? .orderedAscending : .orderedDescending)
                if better { best = index }
            } else {
                best = index
            }
        }
        return best
    }

    private static func sameType(_ a: CellValue, _ b: CellValue) -> Bool {
        switch (a, b) {
        case (.number, .number), (.text, .text), (.bool, .bool): true
        default: false
        }
    }
}
