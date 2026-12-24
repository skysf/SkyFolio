import Foundation

/// 结果是一块值的函数（Excel 365 的动态数组）。写在一格里，结果从那一格往右往下铺（ArraySpill）。
enum ArrayFunctions {
    static let all: [FunctionSpec] = [
        FunctionSpec("FILTER", 2...3, takes: ParameterKinds(.range, .range, .branch), returns: .array, filter),
        FunctionSpec("SORT", 1...4, takes: ParameterKinds(.range, .range, .range), returns: .array, sort),
        FunctionSpec("SORTBY", 2...FunctionSpec.many, takes: ParameterKinds(.range, repeating: [.range, .value]), returns: .array, sortBy),
        FunctionSpec("UNIQUE", 1...3, takes: ParameterKinds(.range), returns: .array, unique),
        FunctionSpec("SEQUENCE", 1...4, returns: .array, sequence),
        FunctionSpec("TRANSPOSE", 1...1, takes: .arrays, returns: .array, { arguments throws(CellError) in
            .array(try arguments.matrix(0).transposed)
        }),
        FunctionSpec("TAKE", 2...3, takes: ParameterKinds(.range), returns: .array, { arguments throws(CellError) in
            try slice(arguments, taking: true)
        }),
        FunctionSpec("DROP", 2...3, takes: ParameterKinds(.range), returns: .array, { arguments throws(CellError) in
            try slice(arguments, taking: false)
        }),
        FunctionSpec("CHOOSEROWS", 2...FunctionSpec.many, takes: .ranges, returns: .array, { arguments throws(CellError) in
            try choose(arguments, rows: true)
        }),
        FunctionSpec("CHOOSECOLS", 2...FunctionSpec.many, takes: .ranges, returns: .array, { arguments throws(CellError) in
            try choose(arguments, rows: false)
        }),
        FunctionSpec("VSTACK", 1...FunctionSpec.many, takes: .ranges, returns: .array, { arguments throws(CellError) in
            try stack(arguments, vertical: true)
        }),
        FunctionSpec("HSTACK", 1...FunctionSpec.many, takes: .ranges, returns: .array, { arguments throws(CellError) in
            try stack(arguments, vertical: false)
        }),
        FunctionSpec("TOCOL", 1...3, takes: ParameterKinds(.range), returns: .array, { arguments throws(CellError) in
            try flatten(arguments, toColumn: true)
        }),
        FunctionSpec("TOROW", 1...3, takes: ParameterKinds(.range), returns: .array, { arguments throws(CellError) in
            try flatten(arguments, toColumn: false)
        }),
        FunctionSpec("WRAPROWS", 2...3, takes: ParameterKinds(.range), returns: .array, { arguments throws(CellError) in
            try wrap(arguments, rows: true)
        }),
        FunctionSpec("WRAPCOLS", 2...3, takes: ParameterKinds(.range), returns: .array, { arguments throws(CellError) in
            try wrap(arguments, rows: false)
        }),
        FunctionSpec("EXPAND", 2...4, takes: ParameterKinds(.range), returns: .array, expand),
    ]

    static let operators: [FunctionSpec] = [
        FunctionSpec("ANCHORARRAY", 1...1, takes: .ranges, returns: .area, spilled),
        FunctionSpec("SINGLE", 1...1, takes: .ranges, { arguments throws(CellError) in arguments.scalar(0) }),
    ]

    /// 数组是空的：没有一条符合条件。
    static let noResult = CellError.other("#CALC!")

    /// `D2#`：D2 的数组公式铺到的整块。D2 不是起始格就是 #REF!。
    private static func spilled(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        if case .value(.error(let error)) = arguments[0] { throw error }
        guard let area = arguments.area(0), area.range.start == area.range.end,
              let range = arguments.context.arrayRange(sheet: area.sheet, at: area.range.start) else { throw CellError.ref }
        return .area(Area(sheet: area.sheet, range: range))
    }

    /// FILTER(表, 条件, [一条都没有时])：条件是一列就挑行，是一行就挑列。
    private static func filter(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let table = try arguments.matrix(0), include = try arguments.matrix(1)
        let vertical = include.columns == 1 && include.rows == table.rows
        guard vertical || (include.rows == 1 && include.columns == table.columns) else { throw CellError.value }
        var kept: [Int] = []
        for (index, value) in include.values.enumerated() where try Coercion.bool(value) { kept.append(index) }
        guard !kept.isEmpty else {
            guard !arguments.isOmitted(2) else { throw noResult }
            return arguments[2]
        }
        return .array(try table.byRows(vertical) { grid throws(CellError) in try grid.picking(rows: kept) })
    }

    // MARK: - 排序

    /// SORT(表, [按第几列=1], [1 从小到大 / -1 从大到小], [按列排=FALSE])。第几列、顺序都可以给一串：先按第一个，一样再按下一个。
    private static func sort(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let table = try arguments.matrix(0)
        let vertical = !(try arguments.bool(3, default: false))
        let indices = arguments.isOmitted(1) ? [1] : try integers(arguments, 1)
        let orders = arguments.isOmitted(2) ? [1] : try integers(arguments, 2)
        guard orders.count == 1 || orders.count == indices.count else { throw CellError.value }
        return .array(try table.byRows(vertical) { grid throws(CellError) in
            var keys: [(values: [CellValue], descending: Bool)] = []
            for (position, index) in indices.enumerated() {
                guard (1...grid.columns).contains(index) else { throw CellError.value }
                keys.append(((0..<grid.rows).map { grid[$0, index - 1] }, try isDescending(orders.count == 1 ? orders[0] : orders[position])))
            }
            return try grid.picking(rows: sorted(grid.rows, by: keys))
        })
    }

    /// SORTBY(表, 依据1, [顺序1], 依据2, [顺序2], …)：按另外给的一列（一行）排。
    private static func sortBy(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let table = try arguments.matrix(0)
        var keys: [(values: [CellValue], descending: Bool)] = []
        var vertical: Bool?
        for index in stride(from: 1, to: arguments.count, by: 2) {
            let key = try arguments.matrix(index)
            let isColumn = key.columns == 1 && key.rows == table.rows
            guard isColumn || (key.rows == 1 && key.columns == table.columns), vertical ?? isColumn == isColumn else { throw CellError.value }
            vertical = isColumn
            keys.append((key.values, try isDescending(try arguments.integer(index + 1, default: 1))))
        }
        return .array(try table.byRows(vertical ?? true) { grid throws(CellError) in try grid.picking(rows: sorted(grid.rows, by: keys)) })
    }

    private static func isDescending(_ order: Int) throws(CellError) -> Bool {
        guard order == 1 || order == -1 else { throw CellError.value }
        return order == -1
    }

    private static func sorted(_ count: Int, by keys: [(values: [CellValue], descending: Bool)]) -> [Int] {
        (0..<count).sorted { a, b in
            for key in keys {
                let x = key.values[a], y = key.values[b]
                // 空格子不管从小到大还是从大到小都在最后。
                if x == .empty || y == .empty {
                    if x == y { continue }
                    return y == .empty
                }
                switch order(x, y) {
                case .orderedSame: continue
                case .orderedAscending: return !key.descending
                case .orderedDescending: return key.descending
                }
            }
            return a < b   // 一样的保持原来的先后
        }
    }

    /// 数字 < 文字 < 逻辑值 < 错误，错误按 Excel 的编号排。
    private static func order(_ a: CellValue, _ b: CellValue) -> ComparisonResult {
        if case .error(let x) = a, case .error(let y) = b {
            let codes: [CellError] = [.null, .div0, .value, .ref, .name, .num, .na]
            let (left, right) = (codes.firstIndex(of: x) ?? codes.count, codes.firstIndex(of: y) ?? codes.count)
            return left < right ? .orderedAscending : left > right ? .orderedDescending : .orderedSame
        }
        return Operators.compare(a, b)
    }

    // MARK: - 去重

    /// UNIQUE(表, [按列=FALSE], [只要出现一次的=FALSE])。文字不分大小写，留第一次出现的写法。
    private static func unique(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let table = try arguments.matrix(0)
        let vertical = !(try arguments.bool(1, default: false))
        let once = try arguments.bool(2, default: false)
        return .array(try table.byRows(vertical) { grid throws(CellError) in
            var counts: [[CellValue]: Int] = [:]
            var first: [(row: Int, key: [CellValue])] = []
            for row in 0..<grid.rows {
                let key = grid.row(row).map { value -> CellValue in
                    if case .text(let text) = value { return .text(text.folding(options: .caseInsensitive, locale: nil)) }
                    return value
                }
                if counts[key, default: 0] == 0 { first.append((row, key)) }
                counts[key, default: 0] += 1
            }
            let kept = first.filter { !once || counts[$0.key] == 1 }.map(\.row)
            guard !kept.isEmpty else { throw noResult }
            return try grid.picking(rows: kept)
        })
    }

    // MARK: - 造一块、切一块、拼起来

    /// SEQUENCE(几行, [几列=1], [从几开始=1], [每次加几=1])：先往右再往下数。
    private static func sequence(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let rows = try arguments.integer(0, default: 1), columns = try arguments.integer(1, default: 1)
        guard rows > 0, columns > 0 else { throw rows < 0 || columns < 0 ? CellError.value : noResult }
        let start = try arguments.number(2, default: 1), step = try arguments.number(3, default: 1)
        return .array(try Grid(rows: rows, columns: columns) { row, column throws(CellError) in
            .number(try Operators.checked(start + step * Decimal(row * columns + column)))
        })
    }

    /// TAKE / DROP(表, 几行, [几列])：正的从头数，负的从尾数。
    private static func slice(_ arguments: FunctionArguments, taking: Bool) throws(CellError) -> EvalValue {
        let table = try arguments.matrix(0)
        func kept(_ index: Int, of count: Int) throws(CellError) -> Range<Int> {
            guard !arguments.isOmitted(index) else { return 0..<count }
            let amount = try arguments.integer(index)
            let size = min(amount.magnitude, UInt(count))
            let length = Int(size)
            let range = taking
                ? (amount >= 0 ? 0..<length : (count - length)..<count)
                : (amount >= 0 ? length..<count : 0..<(count - length))
            guard !range.isEmpty else { throw noResult }
            return range
        }
        let rows = try kept(1, of: table.rows), columns = try kept(2, of: table.columns)
        return .array(try Grid(rows: rows.count, columns: columns.count) { table[rows.lowerBound + $0, columns.lowerBound + $1] })
    }

    /// CHOOSEROWS / CHOOSECOLS(表, 第几个, …)：负的从尾数，可以重复。
    private static func choose(_ arguments: FunctionArguments, rows: Bool) throws(CellError) -> EvalValue {
        let table = try arguments.matrix(0)
        var picked: [Int] = []
        for index in 1..<arguments.count { picked += try integers(arguments, index) }
        return .array(try table.byRows(rows) { grid throws(CellError) in
            guard picked.allSatisfy({ $0 != 0 && $0.magnitude <= UInt(grid.rows) }) else { throw CellError.value }
            return try grid.picking(rows: picked.map { $0 > 0 ? $0 - 1 : grid.rows + $0 })
        })
    }

    /// VSTACK、HSTACK：上下、左右拼起来，短的一边补 #N/A。
    private static func stack(_ arguments: FunctionArguments, vertical: Bool) throws(CellError) -> EvalValue {
        var parts: [Grid] = []
        for index in 0..<arguments.count {
            let grid = try arguments.matrix(index)
            parts.append(vertical ? grid : grid.transposed)
        }
        let width = parts.map(\.columns).max() ?? 1
        guard parts.reduce(0, { $0 + $1.rows }) * width <= Grid.limit else { throw CellError.num }
        var values: [CellValue] = []
        for part in parts {
            for row in 0..<part.rows { values += Array(part.row(row)) + Array(repeating: .error(.na), count: width - part.columns) }
        }
        let result = Grid(rows: values.count / width, columns: width, values: values)
        return .array(vertical ? result : result.transposed)
    }

    /// TOCOL / TOROW(表, [忽略=0], [先往下=FALSE])：忽略 1 空格子、2 错误、3 两样都。
    private static func flatten(_ arguments: FunctionArguments, toColumn: Bool) throws(CellError) -> EvalValue {
        let table = try arguments.matrix(0)
        let ignore = try arguments.integer(1, default: 0)
        guard (0...3).contains(ignore) else { throw CellError.value }
        let source = try arguments.bool(2, default: false) ? table.transposed : table
        let kept = source.values.filter { value in
            if value == .empty { return ignore & 1 == 0 }
            if case .error = value { return ignore & 2 == 0 }
            return true
        }
        guard !kept.isEmpty else { throw noResult }
        return .array(Grid(rows: toColumn ? kept.count : 1, columns: toColumn ? 1 : kept.count, values: kept))
    }

    /// WRAPROWS / WRAPCOLS(一行或一列, 每行（列）几个, [补什么=#N/A])。
    private static func wrap(_ arguments: FunctionArguments, rows: Bool) throws(CellError) -> EvalValue {
        let list = try arguments.matrix(0)
        guard list.isVector else { throw CellError.value }
        let width = try arguments.integer(1)
        guard width >= 1 else { throw CellError.num }
        let pad = arguments.isOmitted(2) ? CellValue.error(.na) : arguments.scalar(2)
        let columns = min(width, list.values.count)
        let result = try Grid(rows: (list.values.count + columns - 1) / columns, columns: columns) {
            let index = $0 * columns + $1
            return index < list.values.count ? list.values[index] : pad
        }
        return .array(rows ? result : result.transposed)
    }

    /// EXPAND(表, 几行, [几列], [补什么=#N/A])。
    private static func expand(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let table = try arguments.matrix(0)
        let rows = try arguments.integer(1, default: table.rows), columns = try arguments.integer(2, default: table.columns)
        guard rows >= table.rows, columns >= table.columns else { throw CellError.value }
        let pad = arguments.isOmitted(3) ? CellValue.error(.na) : arguments.scalar(3)
        return .array(try Grid(rows: rows, columns: columns) { $0 < table.rows && $1 < table.columns ? table[$0, $1] : pad })
    }

    private static func integers(_ arguments: FunctionArguments, _ index: Int) throws(CellError) -> [Int] {
        var result: [Int] = []
        for value in try arguments.matrix(index).values {
            guard let number = DecimalMath.int(try Coercion.number(value)) else { throw CellError.value }
            result.append(number)
        }
        return result
    }
}
