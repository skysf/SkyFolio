import Foundation

/// 函数拿到的参数。取参和类型转换统一在这里做一次，不在每个函数里各写一遍（设计 5.2 节）。
/// 转不了的抛出 `CellError`，就是格子里要显示的那个错误。
final class FunctionArguments {
    private let nodes: [FormulaNode]
    let evaluator: Evaluator
    private var evaluated: [EvalValue?]

    init(nodes: [FormulaNode], evaluator: Evaluator) {
        self.nodes = nodes
        self.evaluator = evaluator
        evaluated = Array(repeating: nil, count: nodes.count)
    }

    var context: any EvaluationContext { evaluator.context }
    var count: Int { nodes.count }

    // 用到才算，取形状和取值也共用同一次结果，免得嵌套公式反复重算。
    subscript(index: Int) -> EvalValue {
        if let value = evaluated[index] { return value }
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
        try Coercion.number(scalar(index))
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

    /// XLOOKUP 的结果区域必须和查找区域等形；不能把一个值冒充多格的表，或者越过原引用取值。
    func grid(_ index: Int, shapedLike shape: Grid) throws(CellError) -> Grid {
        guard let area = area(index) else {
            guard shape.rows == 1, shape.columns == 1 else { throw CellError.value }
            return Grid(single: try errorChecked(scalar(index)))
        }
        let end = CellAddress(row: area.range.start.row + shape.rows - 1, column: area.range.start.column + shape.columns - 1)
        guard end.row < CellAddress.maxRows, end.column < CellAddress.maxColumns else { throw CellError.ref }
        return try Grid(area: Area(sheet: area.sheet, range: CellRange(area.range.start, end)),
                        rows: shape.rows, columns: shape.columns, context: context)
    }

    /// 比较原引用形状，不能让 usedRange 的裁剪掩盖参数错误。
    func requireSameShape(_ first: Int, _ second: Int) throws(CellError) {
        let a = area(first)?.range
        let b = area(second)?.range
        guard (a?.rowCount ?? 1) == (b?.rowCount ?? 1),
              (a?.columnCount ?? 1) == (b?.columnCount ?? 1) else { throw CellError.value }
    }

    private func errorChecked(_ value: CellValue) throws(CellError) -> CellValue {
        if case .error(let error) = value { throw error }
        return value
    }
}

/// 一块二维的值，行优先存放。
struct Grid {
    let rows: Int
    let columns: Int
    private(set) var values: [CellValue]

    init(single value: CellValue) {
        rows = 1
        columns = 1
        values = [value]
    }

    init(area: Area, rows: Int, columns: Int, context: any EvaluationContext) throws(CellError) {
        // 一百万格以上的区域多半是写错了（比如 A:Z 整列又没有被裁掉），不要把内存撑爆。
        guard rows * columns <= 1_000_000 else { throw CellError.num }
        self.rows = rows
        self.columns = columns
        var values = [CellValue](repeating: .empty, count: rows * columns)
        for (address, value) in context.entries(in: area) {
            values[(address.row - area.range.start.row) * columns + (address.column - area.range.start.column)] = value
        }
        self.values = values
    }

    subscript(row: Int, column: Int) -> CellValue {
        values[row * columns + column]
    }

    /// 一行或者一列。
    var isVector: Bool { rows == 1 || columns == 1 }
}
