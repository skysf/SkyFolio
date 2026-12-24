import Foundation

/// 一块解析好的区域：哪张 sheet（在工作簿里的位置）、哪些格子。
struct Area: Hashable, Sendable {
    let sheet: Int
    let range: CellRange
}

enum AreaEntryFilter {
    case all
    case subtotal(ignoreHiddenRows: Bool)
    /// AGGREGATE：藏着的行（连同筛掉的）、嵌套的小计算不算看选项。
    case aggregate(ignoreHiddenRows: Bool, ignoreNested: Bool)
}

/// 求值时看得到的东西，由 Recalculator 提供（设计 5.5 节）。
protocol EvaluationContext {
    var currentSheet: Int { get }
    var currentCell: CellAddress { get }
    var dateSystem: DateSystem { get }
    var todaySerial: Int { get }
    /// 今天过了多少（0 到 1）：NOW 用。
    var dayFraction: Decimal { get }
    func sheetIndex(named name: String) -> Int?
    func sheetName(_ index: Int) -> String?
    var sheetCount: Int { get }
    func value(sheet: Int, at address: CellAddress) -> CellValue
    /// 区域里有值的格子（空格子不在里面），行优先。
    func entries(in area: Area, filter: AreaEntryFilter) -> [(address: CellAddress, value: CellValue)]
    func validateSubtotal(in area: Area, ignoreHiddenRows: Bool) throws(CellError)
    func usedRange(sheet: Int) -> CellRange?
    /// 这一格是数组公式的起始格时，它铺到的整块。
    func arrayRange(sheet: Int, at address: CellAddress) -> CellRange?
    func hasFormula(sheet: Int, at address: CellAddress) -> Bool
}

extension EvaluationContext {
    var dayFraction: Decimal { 0 }
    var sheetCount: Int { 1 }
    func sheetName(_ index: Int) -> String? { nil }
    func arrayRange(sheet: Int, at address: CellAddress) -> CellRange? { nil }
    func hasFormula(sheet: Int, at address: CellAddress) -> Bool { false }

    func entries(in area: Area) -> [(address: CellAddress, value: CellValue)] {
        entries(in: area, filter: .all)
    }

    func validateSubtotal(in area: Area, ignoreHiddenRows: Bool) throws(CellError) {}
}

/// 求值的中间结果：一个值、一块区域（交给函数自己决定怎么用）、一块算出来的值，或者函数里空着的参数。
enum EvalValue {
    case value(CellValue)
    case area(Area)
    /// 数组常量、数组公式的中间结果：和格子没有关系了。
    case array(Grid)
    case missing
}

/// 求值。同一个公式有两种算法（Excel 也是这样）：
/// - 普通公式：要一个值的地方给了区域，取和公式同一行（或同一列）的那一格，叫隐式交集。
/// - 数组公式（`arrays`）：给了区域就逐格算，结果是一块值。文件里标成数组公式的、输入时用得上数组的（FormulaArrays）按这个算。
/// 数组常量和 FILTER 这类函数的结果不是区域，两种算法里都逐个算。
struct Evaluator {
    let context: any EvaluationContext
    var arrays = false
    /// LET 起的名字。
    var variables: [String: EvalValue] = [:]

    func evaluate(_ node: FormulaNode) -> EvalValue {
        switch node {
        case .number(let value): return .value(.number(value))
        case .text(let value): return .value(.text(value))
        case .bool(let value): return .value(.bool(value))
        case .error(let error): return .value(.error(error))
        case .array(let grid): return .array(grid)
        case .missing: return .missing
        case .reference(let reference):
            guard let area = resolve(reference) else { return .value(.error(.ref)) }
            return .area(area)
        // 能算的公式里没有这两样：排计划时已经换成普通引用，换不了的不进求值（ReferenceBinder）。
        case .name, .structured: return .value(.error(.name))
        case .variable(let name): return variables[name] ?? .value(.error(.name))
        case .dynamicRange(let first, let last): return spanning(evaluate(first), evaluate(last))
        case .negate(let operand): return mapping(operand, Operators.negate)
        case .unaryPlus(let operand): return evaluate(operand)
        case .percent(let operand): return mapping(operand, Operators.percent)
        case .binary(let op, let left, let right):
            let system = context.dateSystem
            return combining(operand(left), operand(right)) { Operators.apply(op, $0, $1, system: system) }
        case .call(let name, let arguments): return call(name, arguments)
        case .binding(let names, let values, let body):
            var inner = self
            for (name, value) in zip(names, values) { inner.variables[name] = inner.evaluate(value) }
            return inner.evaluate(body)
        }
    }

    func resolve(_ reference: ReferenceToken) -> Area? {
        let sheet = reference.sheet.map { context.sheetIndex(named: $0) } ?? context.currentSheet
        return sheet.map { Area(sheet: $0, range: reference.range) }
    }

    func scalar(_ node: FormulaNode) -> CellValue {
        scalar(evaluate(node))
    }

    func scalar(_ value: EvalValue) -> CellValue {
        switch value {
        case .value(let value): value
        case .missing: .empty
        case .area(let area): intersect(area)
        case .array(let grid): grid[0, 0]
        }
    }

    /// 隐式交集：要一个值、给的却是区域时，取和公式同一行（单列区域）或同一列（单行区域）的那一格，对不上就是 #VALUE!。
    /// 老版 Excel 一直这么算，`=A1:A10*2` 写在第 3 行就是 A3*2。
    func intersect(_ area: Area) -> CellValue {
        let range = area.range
        let here = context.currentCell
        if range.rowCount == 1, range.columnCount == 1 {
            return context.value(sheet: area.sheet, at: range.start)
        }
        if range.columnCount == 1, (range.start.row...range.end.row).contains(here.row) {
            return context.value(sheet: area.sheet, at: CellAddress(row: here.row, column: range.start.column))
        }
        if range.rowCount == 1, (range.start.column...range.end.column).contains(here.column) {
            return context.value(sheet: area.sheet, at: CellAddress(row: range.start.row, column: here.column))
        }
        return .error(.value)
    }

    // MARK: - 数组

    /// 一块区域变成一块值。整列、整行只取到有内容的地方：几张表里最远的那一行（列），几个整列一起算时长短才一样。
    /// 写明了起止的区域一格不少。
    func grid(of area: Area) throws(CellError) -> Grid {
        let range = trimmed(area.range)
        return try Grid(area: Area(sheet: area.sheet, range: range), rows: range.rowCount, columns: range.columnCount, context: context)
    }

    func trimmed(_ whole: CellRange) -> CellRange {
        var rows = whole.rowCount, columns = whole.columnCount
        let wholeColumns = whole.end.row == CellAddress.maxRows - 1
        let wholeRows = whole.end.column == CellAddress.maxColumns - 1
        if wholeColumns || wholeRows {
            let used = (0..<context.sheetCount).compactMap(context.usedRange)
            let bottom = used.map(\.end.row).max() ?? 0, right = used.map(\.end.column).max() ?? 0
            if wholeColumns { rows = min(rows, max(bottom - whole.start.row + 1, 1)) }
            if wholeRows { columns = min(columns, max(right - whole.start.column + 1, 1)) }
        }
        return CellRange(whole.start, CellAddress(row: whole.start.row + rows - 1, column: whole.start.column + columns - 1))
    }

    /// 任何结果当一块值看。
    func grid(_ value: EvalValue) throws(CellError) -> Grid {
        switch value {
        case .value(let value): return Grid(single: value)
        case .missing: return Grid(single: .empty)
        case .array(let grid): return grid
        case .area(let area): return try grid(of: area)
        }
    }

    /// 运算的一边：一个值，或者一块要逐个算的值。
    private func operand(_ node: FormulaNode) -> EvalValue { spread(evaluate(node)) }

    func spread(_ value: EvalValue, wholeAreas: Bool? = nil) -> EvalValue {
        switch value {
        case .value: return value
        case .missing: return .value(.empty)
        case .array(let grid): return grid.isSingle ? .value(grid[0, 0]) : value
        case .area(let area):
            guard wholeAreas ?? arrays, area.range.start != area.range.end else { return .value(intersect(area)) }
            do throws(CellError) { return spread(.array(try grid(of: area))) } catch { return .value(.error(error)) }
        }
    }

    private func mapping(_ node: FormulaNode, _ transform: (CellValue) -> CellValue) -> EvalValue {
        switch operand(node) {
        case .value(let value): return .value(transform(value))
        case .array(let grid): return .array(Grid(rows: grid.rows, columns: grid.columns, values: grid.values.map(transform)))
        default: return .value(.error(.value))
        }
    }

    private func combining(_ left: EvalValue, _ right: EvalValue, _ apply: (CellValue, CellValue) -> CellValue) -> EvalValue {
        if case .value(let a) = left, case .value(let b) = right { return .value(apply(a, b)) }
        do throws(CellError) {
            let a = try grid(left), b = try grid(right)
            return .array(try Grid(rows: max(a.rows, b.rows), columns: max(a.columns, b.columns)) { row, column in
                apply(a.broadcast(row, column), b.broadcast(row, column))
            })
        } catch { return .value(.error(error)) }
    }

    /// `A1:INDEX(…)`：两头都是同一张表上的引用，合成把它们围起来的一块。
    private func spanning(_ first: EvalValue, _ last: EvalValue) -> EvalValue {
        if case .value(.error(let error)) = first { return .value(.error(error)) }
        if case .value(.error(let error)) = last { return .value(.error(error)) }
        guard case .area(let a) = first, case .area(let b) = last, a.sheet == b.sheet else { return .value(.error(.value)) }
        return .area(Area(sheet: a.sheet, range: a.range.union(b.range)))
    }

    // MARK: - 函数

    private func call(_ name: String, _ nodes: [FormulaNode]) -> EvalValue {
        guard let spec = FunctionLibrary.spec(named: name) else { return .value(.error(.name)) }
        guard spec.argumentCountIssue(nodes.count) == nil else { return .value(.error(.value)) }
        let arguments = FunctionArguments(nodes: nodes, kinds: spec.parameters, evaluator: self)
        do throws(CellError) {
            if let array = try lifted(spec, arguments) { return array }
            if FunctionLibrary.toolPak.contains(name) { try arguments.rejectBlanks() }
            return try spec.evaluate(arguments)
        } catch {
            return .value(.error(error))
        }
    }

    /// 要一个值的参数给了数组：逐个算，结果也是数组。没有这种参数返回 nil，照常算一次。
    /// 先看式子可不可能是数组再求值：普通公式里 IF、IFS 没走到的分支照旧不碰。
    private func lifted(_ spec: FunctionSpec, _ arguments: FunctionArguments) throws(CellError) -> EvalValue? {
        var rows = 1, columns = 1
        for index in 0..<arguments.count where spec.parameters[index] == .value && arguments.mayBeArray(index) {
            guard let grid = arguments.spread(index, wholeAreas: arrays) else { continue }
            rows = max(rows, grid.rows)
            columns = max(columns, grid.columns)
        }
        guard rows > 1 || columns > 1 else { return nil }
        // 分支是一块区域时也逐格取，结果跟着它的大小：CHOOSE({1,2},B1:B3,A1:A3) 是三行两列。
        for index in 0..<arguments.count where spec.parameters[index] == .branch {
            guard let grid = arguments.spread(index, wholeAreas: true) else { continue }
            rows = max(rows, grid.rows)
            columns = max(columns, grid.columns)
        }
        return .array(try Grid(rows: rows, columns: columns) { row, column in
            do throws(CellError) {
                return scalar(try spec.evaluate(arguments.element(row, column)))
            } catch { return .error(error) }
        })
    }
}
