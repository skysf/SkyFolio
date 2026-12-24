import Foundation

/// 函数拿到的参数。取参和类型转换统一在这里做一次，不在每个函数里各写一遍（设计 5.2 节）。
/// 转不了的抛出 `CellError`，就是格子里要显示的那个错误。
final class FunctionArguments {
    private let nodes: [FormulaNode]
    private let kinds: ParameterKinds
    let evaluator: Evaluator
    private var evaluated: [EvalValue?]

    init(nodes: [FormulaNode], kinds: ParameterKinds, evaluator: Evaluator) {
        self.nodes = nodes
        self.kinds = kinds
        self.evaluator = evaluator
        evaluated = Array(repeating: nil, count: nodes.count)
    }

    /// 逐个算时第 (row, column) 个的参数：要一个值的换成数组里对应的那个，整块拿走的照旧（只求一次值，几份共用）。
    func element(_ row: Int, _ column: Int) -> FunctionArguments {
        let copy = FunctionArguments(nodes: nodes, kinds: kinds, evaluator: evaluator)
        for index in nodes.indices {
            let value = self[index]
            switch kinds[index] {
            case .range, .array, .position: copy.evaluated[index] = value
            case .value, .branch:
                if case .array(let grid) = value {
                    copy.evaluated[index] = .value(grid.broadcast(row, column))
                } else {
                    copy.evaluated[index] = value
                }
            }
        }
        return copy
    }

    /// 第 `index` 个参数展开成一块值，不是一块的返回 nil。展开的结果记下来，逐个取的时候不用每次重来。
    func spread(_ index: Int, wholeAreas: Bool) -> Grid? {
        let value = evaluator.spread(self[index], wholeAreas: wholeAreas)
        guard case .array(let grid) = value else { return nil }
        evaluated[index] = value
        return grid
    }

    /// 这个参数有没有可能是数组，不求值就能看出来（FormulaArrays）。
    func mayBeArray(_ index: Int) -> Bool {
        evaluator.variables.isEmpty ? FormulaArrays.shape(of: nodes[index]).mayBeArray(evaluator.arrays) : true
    }

    var context: any EvaluationContext { evaluator.context }
    var count: Int { nodes.count }

    // 用到才算，取形状和取值也共用同一次结果，免得嵌套公式反复重算。
    subscript(index: Int) -> EvalValue {
        if let value = evaluated[index] { return value }
        var evaluator = evaluator
        if kinds[index] == .array { evaluator.arrays = true }
        let value = evaluator.evaluate(nodes[index])
        evaluated[index] = value
        return value
    }

    var values: some Sequence<EvalValue> { nodes.indices.lazy.map { self[$0] } }

    /// 没写，或者写了但空着（PMT(r, n, pv, , 1) 的第 4 个）。
    func isOmitted(_ index: Int) -> Bool {
        guard index < count else { return true }
        if case .missing = nodes[index] { return true }
        return false
    }

    /// 当一个值用：区域按隐式交集取一格。
    func scalar(_ index: Int) -> CellValue {
        index < count ? evaluator.scalar(self[index]) : .empty
    }

    func number(_ index: Int) throws(CellError) -> Decimal {
        try Coercion.number(scalar(index), system: context.dateSystem)
    }

    /// 分析工具库的函数（FunctionLibrary.toolPak）：直接给的逻辑值、空着的参数都不收。
    func rejectBlanks() throws(CellError) {
        for index in nodes.indices {
            if case .missing = nodes[index] { throw CellError.na }
            if case .area(let area) = self[index], kinds[index] == .range || area.range.start != area.range.end { continue }
            if case .array = self[index] { continue }
            if case .bool = scalar(index) { throw CellError.value }
        }
    }

    func number(_ index: Int, default fallback: Decimal) throws(CellError) -> Decimal {
        isOmitted(index) ? fallback : try number(index)
    }

    func double(_ index: Int) throws(CellError) -> Double {
        DecimalMath.double(try number(index))
    }

    func double(_ index: Int, default fallback: Double) throws(CellError) -> Double {
        isOmitted(index) ? fallback : try double(index)
    }

    /// 整数参数：Excel 一律向零截断（ROUND(x, 1.9) 按 1 位算）。
    func integer(_ index: Int) throws(CellError) -> Int {
        guard let value = DecimalMath.int(try number(index)) else { throw CellError.num }
        return value
    }

    func integer(_ index: Int, default fallback: Int) throws(CellError) -> Int {
        isOmitted(index) ? fallback : try integer(index)
    }

    func text(_ index: Int) throws(CellError) -> String {
        try Coercion.text(scalar(index))
    }

    func bool(_ index: Int, default fallback: Bool) throws(CellError) -> Bool {
        isOmitted(index) ? fallback : try Coercion.bool(scalar(index))
    }

    func area(_ index: Int) -> Area? {
        guard index < count, case .area(let area) = self[index] else { return nil }
        return area
    }

    /// 参数当二维表取出来：区域，或者单个值（1×1）。
    /// 整列、整行引用（A:A）裁掉「用到的范围」以外的尾部，左上角不动，位置照样对得上。
    func grid(_ index: Int) throws(CellError) -> Grid {
        let value = self[index]
        if case .array(let grid) = value { return grid }
        guard case .area(let area) = value else { return Grid(single: try errorChecked(evaluator.scalar(value))) }
        var range = area.range
        if let used = context.usedRange(sheet: area.sheet) {
            let bottom = min(range.end.row, max(used.end.row, range.start.row))
            let right = min(range.end.column, max(used.end.column, range.start.column))
            range = CellRange(range.start, CellAddress(row: bottom, column: right))
        } else {
            range = CellRange(range.start)
        }
        return try Grid(area: Area(sheet: area.sheet, range: range), rows: range.rowCount, columns: range.columnCount,
                        context: context)
    }

    /// 参数原样当一块值取出来：写明了起止的区域一格不少，错误也留在格子里。FILTER、SORT 这类要和别的参数对齐大小的用它。
    func matrix(_ index: Int) throws(CellError) -> Grid { try evaluator.grid(self[index]) }

    private func errorChecked(_ value: CellValue) throws(CellError) -> CellValue {
        if case .error(let error) = value { throw error }
        return value
    }
}
