import Foundation

/// 查找函数。
enum LookupFunctions {
    static let all: [FunctionSpec] = [
        FunctionSpec("VLOOKUP", 3...4, takes: ParameterKinds(.value, .range), verticalLookup),
        FunctionSpec("HLOOKUP", 3...4, takes: ParameterKinds(.value, .range), horizontalLookup),
        FunctionSpec("LOOKUP", 2...3, takes: ParameterKinds(.value, .array, .array), lookup),
        FunctionSpec("MATCH", 2...3, takes: ParameterKinds(.value, .range), match),
        FunctionSpec("XMATCH", 2...4, takes: ParameterKinds(.value, .range), exactMatch),
        FunctionSpec("INDEX", 2...3, takes: ParameterKinds(.array), returns: .area, index),
        FunctionSpec("XLOOKUP", 3...6, takes: ParameterKinds(.value, .range, .range, .branch), returns: .lookup, xlookup),
        FunctionSpec("OFFSET", 3...5, takes: ParameterKinds(.position), returns: .area, offset),
        FunctionSpec("INDIRECT", 1...2, returns: .area, indirect),
        FunctionSpec("ADDRESS", 2...5, address),
        FunctionSpec("ROW", 0...1, takes: ParameterKinds(.position), returns: .arrayOfRange, { arguments throws(CellError) in
            try position(arguments, rows: true)
        }),
        FunctionSpec("COLUMN", 0...1, takes: ParameterKinds(.position), returns: .arrayOfRange, { arguments throws(CellError) in
            try position(arguments, rows: false)
        }),
        FunctionSpec("ROWS", 1...1, takes: ParameterKinds(.position), rows),
        FunctionSpec("COLUMNS", 1...1, takes: ParameterKinds(.position), columns),
    ]

    /// ROW([引用])、COLUMN([引用])：引用（不给就是公式所在的格子）是第几行、第几列。区域在数组公式里是一串，普通公式取第一个。
    /// 2026-10-09 和 Claude Code 端到端时它要用 =ROW(Loan!A5) 标出数据来自哪一行，补上的。
    private static func position(_ arguments: FunctionArguments, rows: Bool) throws(CellError) -> EvalValue {
        func line(_ address: CellAddress) -> Int { rows ? address.row : address.column }
        guard arguments.count > 0, !arguments.isOmitted(0) else { return .value(.number(Decimal(line(arguments.context.currentCell) + 1))) }
        if case .value(.error(let error)) = arguments[0] { throw error }
        guard let area = arguments.area(0) else { throw CellError.value }
        let first = line(area.range.start) + 1
        // 整列和别的整列一起算时，裁到一样长（MAX((B:B<>"")*ROW(B:B)) 找最后一行）。
        let range = arguments.evaluator.trimmed(area.range)
        let count = rows ? range.rowCount : range.columnCount
        guard arguments.evaluator.arrays, count > 1 else { return .value(.number(Decimal(first))) }
        return .array(try Grid(rows: rows ? count : 1, columns: rows ? 1 : count) { .number(Decimal(first + $0 + $1)) })
    }

    /// ROWS(区域)、COLUMNS(区域)：有几行、几列。单个值算 1。
    private static func rows(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .number(Decimal(try size(arguments).rows))
    }

    private static func columns(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .number(Decimal(try size(arguments).columns))
    }

    private static func size(_ arguments: FunctionArguments) throws(CellError) -> (rows: Int, columns: Int) {
        switch arguments[0] {
        case .area(let area): return (area.range.rowCount, area.range.columnCount)
        case .array(let grid): return (grid.rows, grid.columns)
        case .value(.error(let error)): throw error
        case .value, .missing: return (1, 1)
        }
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
        let source = arguments[1]
        let size: Int
        /// 查找的那一行（列）里有值的：第几个、什么值。
        let keys: [(position: Int, value: CellValue)]
        switch source {
        case .area(let table):
            let (start, end) = (table.range.start, table.range.end)
            size = vertical ? table.range.columnCount : table.range.rowCount
            let last = vertical ? CellAddress(row: end.row, column: start.column) : CellAddress(row: start.row, column: end.column)
            keys = arguments.context.entries(in: Area(sheet: table.sheet, range: CellRange(start, last)))
                .map { (vertical ? $0.address.row - start.row : $0.address.column - start.column, $0.value) }
        case .array(let grid):
            size = vertical ? grid.columns : grid.rows
            keys = (0..<(vertical ? grid.rows : grid.columns)).map { ($0, vertical ? grid[$0, 0] : grid[0, $0]) }
        case .value, .missing:
            size = 1
            if case .value(.text) = source { throw CellError.value }
            keys = [(0, try lookupValue(arguments, 1))]
        }
        let requested = try arguments.number(2)
        guard requested >= 1 else { throw CellError.value }
        guard let offset = DecimalMath.int(requested), offset <= size else { throw CellError.ref }
        let approximate = arguments.count == 3 ? true : try Coercion.bool(arguments.scalar(3))

        let values = keys.map(\.value)
        guard let found = approximate ? lastNotGreater(target, in: values) : exactIndex(of: target, in: values, wildcards: true)
        else { throw CellError.na }
        let key = keys[found].position
        let value: CellValue
        switch source {
        case .area(let table):
            value = arguments.context.value(sheet: table.sheet, at: CellAddress(
                row: table.range.start.row + (vertical ? key : offset - 1),
                column: table.range.start.column + (vertical ? offset - 1 : key)))
        case .array(let grid): value = vertical ? grid[key, offset - 1] : grid[offset - 1, key]
        case .value, .missing: value = values[0]
        }
        return value == .empty ? .number(0) : value
    }

    /// LOOKUP(值, 查找的一行或一列, [返回的一行或一列])：总是找不超过它的最后一个，查找的要从小到大排好。
    /// 只给一块表时，查长的那一边（一样长查第一列），返回最后一列（行）。`LOOKUP(2,1/(A1:A9<>""),B1:B9)` 这种
    /// 「最后一个非空」的写法靠它跳过错误值：错误和要找的类型不同，不比。
    private static func lookup(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let target = try lookupValue(arguments, 0)
        let table = try arguments.matrix(1)
        let byColumn = table.columns > table.rows
        let isTable = !table.isVector && arguments.count == 2
        let keys: [CellValue] = table.isVector ? table.values
            : byColumn ? Array(table.row(0)) : (0..<table.rows).map { table[$0, 0] }
        guard table.isVector || isTable else { throw CellError.na }
        guard let found = lastSorted(target, in: keys) else { throw CellError.na }
        let result: CellValue
        if arguments.count > 2 {
            let results = try arguments.matrix(2)
            guard results.isVector else { throw CellError.na }
            guard found < results.values.count else { throw CellError.ref }
            result = results.values[found]
        } else {
            result = isTable ? (byColumn ? table[table.rows - 1, found] : table[found, table.columns - 1]) : keys[found]
        }
        return result == .empty ? .number(0) : result
    }

    /// 二分查找不超过 target 的最后一个，类型不同的（错误、空格子）跳过。查找值比所有的都大时就是最后一个同类型的。
    private static func lastSorted(_ target: CellValue, in list: [CellValue]) -> Int? {
        let comparable = list.indices.filter { sameType(list[$0], target) }
        var low = 0, high = comparable.count
        while low < high {
            let middle = (low + high) / 2
            if Operators.compare(list[comparable[middle]], target) == .orderedDescending { high = middle } else { low = middle + 1 }
        }
        return low > 0 ? comparable[low - 1] : nil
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

    /// INDEX(区域, 行, [列])。只有一行的区域，INDEX(区域, n) 的 n 是列号。行或列给 0（或空着）是整列、整行。
    private static func index(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let row = arguments.isOmitted(1) ? 0 : try arguments.integer(1)
        let column = arguments.count < 3 ? nil : arguments.isOmitted(2) ? 0 : try arguments.integer(2)
        switch arguments[0] {
        case .area(let area):
            return .area(Area(sheet: area.sheet, range: try indexed(area.range, row: row, column: column)))
        case .array(let grid):
            let whole = CellRange(CellAddress(row: 0, column: 0), CellAddress(row: grid.rows - 1, column: grid.columns - 1))
            let picked = try indexed(whole, row: row, column: column)
            return .array(try Grid(rows: picked.rowCount, columns: picked.columnCount) {
                grid[picked.start.row + $0, picked.start.column + $1]
            })
        case .value, .missing:
            guard (0...1).contains(row), (0...1).contains(column ?? 1) else { throw row < 0 ? CellError.value : CellError.ref }
            return .value(arguments.scalar(0))
        }
    }

    /// 静态依赖收集（RecalcPlan）和求值共用这一条。
    static func indexed(_ range: CellRange, row: Int, column: Int?) throws(CellError) -> CellRange {
        // 多行多列的区域只给了行号：整行。
        let wholeRow = column == nil && range.rowCount > 1 && range.columnCount > 1
        guard row == 0 || column == 0 || wholeRow else { return CellRange(try indexCell(in: range, row: row, column: column)) }
        // 只写了行号、又是 0：一行或一列的区域就是它自己。
        let column = column ?? 0
        guard row >= 0, column >= 0 else { throw CellError.value }
        guard row <= range.rowCount, column <= range.columnCount else { throw CellError.ref }
        let rows = row == 0 ? range.start.row...range.end.row : (range.start.row + row - 1)...(range.start.row + row - 1)
        let columns = column == 0 ? range.start.column...range.end.column
            : (range.start.column + column - 1)...(range.start.column + column - 1)
        return CellRange(CellAddress(row: rows.lowerBound, column: columns.lowerBound),
                         CellAddress(row: rows.upperBound, column: columns.upperBound))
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
    /// 返回的区域有好几列（横着查时好几行）的，返回查到的那一整行（列）。
    private static func xlookup(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let keys = try arguments.grid(1)
        guard keys.isVector else { throw CellError.value }
        // 大小按参数原来的写法比，不能让裁掉尾部的查找区域掩盖写错的参数。
        let shape = try extent(arguments, 1), results = try extent(arguments, 2)
        let vertical = shape.columns == 1 && (shape.rows > 1 || results.rows == 1)
        guard vertical ? results.rows == shape.rows : results.columns == shape.columns else { throw CellError.value }
        guard let found = try search(arguments, in: keys, mode: 4, direction: 5) else {
            if arguments.count > 3, !arguments.isOmitted(3) { return arguments[3] }
            throw CellError.na
        }
        switch arguments[2] {
        case .area(let area):
            let start = area.range.start, end = area.range.end
            return .area(Area(sheet: area.sheet, range: vertical
                ? CellRange(CellAddress(row: start.row + found, column: start.column), CellAddress(row: start.row + found, column: end.column))
                : CellRange(CellAddress(row: start.row, column: start.column + found), CellAddress(row: end.row, column: start.column + found))))
        default:
            let grid = try arguments.matrix(2)
            return .array(try Grid(rows: vertical ? 1 : grid.rows, columns: vertical ? grid.columns : 1) {
                vertical ? grid[found, $1] : grid[$0, found]
            })
        }
    }

    /// XMATCH(值, 一行或一列, [匹配方式=0], [搜索方式=1])：规矩和 XLOOKUP 一样，返回位置。
    private static func exactMatch(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let keys = try arguments.grid(1)
        guard keys.isVector else { throw CellError.value }
        guard let found = try search(arguments, in: keys, mode: 2, direction: 3) else { throw CellError.na }
        return .number(Decimal(found + 1))
    }

    private static func extent(_ arguments: FunctionArguments, _ index: Int) throws(CellError) -> (rows: Int, columns: Int) {
        if let range = arguments.area(index)?.range { return (range.rowCount, range.columnCount) }
        let grid = try arguments.matrix(index)
        return (grid.rows, grid.columns)
    }

    private static func search(_ arguments: FunctionArguments, in keys: Grid, mode: Int, direction: Int) throws(CellError) -> Int? {
        let mode = try arguments.integer(mode, default: 0), direction = try arguments.integer(direction, default: 1)
        guard [-1, 0, 1, 2].contains(mode), [-2, -1, 1, 2].contains(direction), !(mode == 2 && abs(direction) == 2) else { throw CellError.value }
        // XLOOKUP、XMATCH 要找的是空格子时，就找第一个空格子（老的查找函数当 0 找）。裁掉的尾部全是空的，第一个就在那里。
        // 一个空格子都没有又允许近似时，空的排在最后，下一个较小的就是最大的那个。
        if arguments.scalar(0) == .empty {
            let count = max(try extent(arguments, 1).rows, try extent(arguments, 1).columns)
            let blank = direction < 0 ? (count > keys.values.count ? count - 1 : keys.values.lastIndex(of: .empty))
                : keys.values.firstIndex(of: .empty) ?? (count > keys.values.count ? keys.values.count : nil)
            guard blank == nil, mode == -1 else { return blank }
            return keys.values.indices.filter(comparable).max { Operators.compare(keys.values[$0], keys.values[$1]) == .orderedAscending }
        }
        func comparable(_ index: Int) -> Bool { if case .error = keys.values[index] { false } else { true } }
        let target = try lookupValue(arguments, 0)
        var order = Array(keys.values.indices)
        if direction < 0 { order.reverse() }
        let ordered = order.map { keys.values[$0] }
        var found = exactIndex(of: target, in: ordered, wildcards: mode == 2)
        if found == nil, mode == 1 || mode == -1 {
            found = nearest(target, in: ordered, larger: mode == 1)
        }
        return found.map { order[$0] }
    }

    // MARK: - 指到哪要算了才知道

    /// OFFSET(起点, 下移几行, 右移几列, [几行], [几列])。行数、列数是负的往回数；移出表外是 #REF!。
    private static func offset(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        if case .value(.error(let error)) = arguments[0] { throw error }
        guard let area = arguments.area(0) else { throw CellError.value }
        func span(_ start: Int, by shift: Int, _ count: Int, limit: Int) throws(CellError) -> ClosedRange<Int> {
            guard count != 0, abs(shift) < limit, abs(count) <= limit else { throw CellError.ref }
            let first = start + shift, last = first + count + (count > 0 ? -1 : 1)
            guard min(first, last) >= 0, max(first, last) < limit else { throw CellError.ref }
            return min(first, last)...max(first, last)
        }
        let rows = try span(area.range.start.row, by: try arguments.integer(1),
                            try arguments.integer(3, default: area.range.rowCount), limit: CellAddress.maxRows)
        let columns = try span(area.range.start.column, by: try arguments.integer(2),
                               try arguments.integer(4, default: area.range.columnCount), limit: CellAddress.maxColumns)
        return .area(Area(sheet: area.sheet, range: CellRange(CellAddress(row: rows.lowerBound, column: columns.lowerBound),
                                                              CellAddress(row: rows.upperBound, column: columns.upperBound))))
    }

    /// INDIRECT("Sheet1!A1")：文字里写的引用。第二个参数是 FALSE 时按 R1C1 写法认：R2C3 是第 2 行第 3 列，R[1]C 是下一行同一列。
    private static func indirect(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let text = try arguments.text(0)
        guard try arguments.bool(1, default: true) else { return .area(try rowColumnArea(text, arguments)) }
        guard case .reference(let reference)? = try? FormulaParser.parse(text), let area = arguments.evaluator.resolve(reference)
        else { throw CellError.ref }
        return .area(area)
    }

    private static func rowColumnArea(_ text: String, _ arguments: FunctionArguments) throws(CellError) -> Area {
        var body = Substring(text)
        var sheet = arguments.context.currentSheet
        if let mark = text.lastIndex(of: "!") {
            // 借一个 A1 引用把 sheet 名（可能带引号）认出来。
            guard case .reference(let reference)? = try? FormulaParser.parse(text[...mark] + "A1"),
                  let index = reference.sheet.flatMap(arguments.context.sheetIndex) else { throw CellError.ref }
            sheet = index
            body = text[text.index(after: mark)...]
        }
        let here = arguments.context.currentCell
        func line(_ scalars: inout ArraySlice<Character>, _ letter: Character, _ current: Int, _ limit: Int) throws(CellError) -> Int? {
            guard let first = scalars.first, first.uppercased() == String(letter) else { return nil }
            scalars = scalars.dropFirst()
            let relative = scalars.first == "["
            if relative { scalars = scalars.dropFirst() }
            let digits = scalars.prefix { $0.isNumber || (relative && $0 == "-") }
            scalars = scalars.dropFirst(digits.count)
            if relative {
                guard scalars.first == "]" else { throw CellError.ref }
                scalars = scalars.dropFirst()
            }
            guard !digits.isEmpty || !relative, let number = digits.isEmpty ? current + 1 : Int(String(digits)) else { throw CellError.ref }
            let index = relative ? current + number : number - 1
            guard (0..<limit).contains(index) else { throw CellError.ref }
            return index
        }
        var corners: [(row: Int?, column: Int?)] = []
        for part in body.split(separator: ":", omittingEmptySubsequences: false) {
            var characters = ArraySlice(Array(part))
            let row = try line(&characters, "R", here.row, CellAddress.maxRows)
            let column = try line(&characters, "C", here.column, CellAddress.maxColumns)
            guard characters.isEmpty, row != nil || column != nil else { throw CellError.ref }
            corners.append((row, column))
        }
        guard let first = corners.first, corners.count <= 2, let last = corners.last,
              (first.row == nil) == (last.row == nil), (first.column == nil) == (last.column == nil) else { throw CellError.ref }
        return Area(sheet: sheet, range: CellRange(
            CellAddress(row: first.row ?? 0, column: first.column ?? 0),
            CellAddress(row: last.row ?? CellAddress.maxRows - 1, column: last.column ?? CellAddress.maxColumns - 1)))
    }

    /// ADDRESS(行, 列, [绝对方式=1], [A1 写法=TRUE], [sheet 名])。
    private static func address(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let row = try arguments.integer(0), column = try arguments.integer(1)
        guard (1...CellAddress.maxRows).contains(row), (1...CellAddress.maxColumns).contains(column) else { throw CellError.value }
        let mode = try arguments.integer(2, default: 1)
        guard (1...4).contains(mode) else { throw CellError.value }
        let rowAbsolute = mode == 1 || mode == 2, columnAbsolute = mode == 1 || mode == 3
        var text: String
        if try arguments.bool(3, default: true) {
            text = ReferenceShift.render(ReferenceToken(sheet: nil, start: ReferencePoint(
                row: row - 1, column: column - 1, rowAbsolute: rowAbsolute, columnAbsolute: columnAbsolute), end: nil))
        } else {
            text = "R" + (rowAbsolute ? "\(row)" : "[\(row)]") + "C" + (columnAbsolute ? "\(column)" : "[\(column)]")
        }
        if !arguments.isOmitted(4) { text = FormulaRewriter.quotedSheetName(try arguments.text(4)) + "!" + text }
        return .text(text)
    }

    // MARK: - 共用的部分

    private static func lookupValue(_ arguments: FunctionArguments, _ index: Int) throws(CellError) -> CellValue {
        let value = arguments.scalar(index)
        if case .error(let error) = value { throw error }
        return value == .empty ? .number(0) : value   // 引用空格子当 0 找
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

    /// 不要求排好序：比 target 大的里面最小的（`larger`），或者比它小的里面最大的。类型不同也比：数字 < 文字 < 逻辑值。
    private static func nearest(_ target: CellValue, in list: [CellValue], larger: Bool) -> Int? {
        var best: Int?
        for (index, value) in list.enumerated() where value != .empty {
            if case .error = value { continue }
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
