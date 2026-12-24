import Foundation

/// 不求值，只看写法，估计一个式子会不会是一块值。两处用：
/// - 输入公式时决定要不要当动态数组（Workbook.enter）。Excel 365 里可能得出多个值的公式都按数组存。
/// - 求值时先看参数可不可能是数组，不可能的照旧用到才算（Evaluator.lifted）。
enum FormulaArrays {
    struct Shape {
        enum Kind: Int { case single, array, area }

        /// `area`：一块区域（普通公式里会取隐式交集）；`array`：数组常量、数组函数或逐个算出来的一块值。
        var kind = Kind.single
        /// 有个要一个值的地方给了区域：普通公式会取隐式交集，按数组算才是 Excel 365 的结果。
        var needsArrays = false

        func mayBeArray(_ arrays: Bool) -> Bool { kind == .array || (arrays && kind == .area) }
    }

    /// 输入的公式要不要当动态数组。`node` 是名字已经换成引用的（ReferenceBinder）。
    static func isDynamic(_ node: FormulaNode) -> Bool {
        let shape = shape(of: node)
        return shape.needsArrays || shape.kind != .single
    }

    static func shape(of node: FormulaNode, variables: [String: Shape] = [:]) -> Shape {
        func shape(_ node: FormulaNode) -> Shape { self.shape(of: node, variables: variables) }
        /// 逐个算的几边：有一边是区域就要按数组算，结果是一块值。
        func combined(_ operands: [Shape]) -> Shape {
            Shape(kind: operands.allSatisfy { $0.kind == .single } ? .single : .array,
                  needsArrays: operands.contains { $0.needsArrays || $0.kind == .area })
        }
        switch node {
        case .number, .text, .bool, .error, .missing: return Shape()
        case .array(let grid): return Shape(kind: grid.isSingle ? .single : .array)
        case .reference(let reference):
            let range = reference.range
            return Shape(kind: range.start == range.end ? .single : .area)
        case .structured, .name, .dynamicRange: return Shape(kind: .area)
        case .variable(let name): return variables[name] ?? Shape(kind: .area)
        case .unaryPlus(let operand): return shape(operand)
        case .negate(let operand), .percent(let operand): return combined([shape(operand)])
        case .binary(_, let left, let right): return combined([shape(left), shape(right)])
        case .binding(let names, let values, let body):
            var inner = variables
            var needs = false
            for (name, value) in zip(names, values) {
                let known = self.shape(of: value, variables: inner)
                needs = needs || known.needsArrays
                inner[name] = known
            }
            let result = self.shape(of: body, variables: inner)
            return Shape(kind: result.kind, needsArrays: result.needsArrays || needs)
        case .call(let name, let arguments):
            // 参数个数不对的，求值时整个是错误，不会是一块。输入 =INDEX() 时也先走到这里，下面按位置取参数前得先认清。
            guard let spec = FunctionLibrary.spec(named: name), spec.argumentCountIssue(arguments.count) == nil else { return Shape() }
            return call(spec, arguments, arguments.map(shape))
        }
    }

    private static func call(_ spec: FunctionSpec, _ nodes: [FormulaNode], _ arguments: [Shape]) -> Shape {
        var result = Shape()
        var isLifted = false, ranges = false
        var branch = Shape.Kind.single
        for (index, argument) in arguments.enumerated() {
            switch spec.parameters[index] {
            case .value:
                isLifted = isLifted || argument.kind != .single
                result.needsArrays = result.needsArrays || argument.needsArrays || argument.kind == .area
            case .branch:
                branch = argument.kind.rawValue > branch.rawValue ? argument.kind : branch
                result.needsArrays = result.needsArrays || argument.needsArrays
            case .range, .position:
                ranges = ranges || argument.kind != .single
                result.needsArrays = result.needsArrays || argument.needsArrays
            case .array: break   // 里面总按数组算，写成普通公式也对
            }
        }
        if isLifted {
            result.kind = .array
            return result
        }
        switch spec.result {
        case .single: break
        case .array: result.kind = .array
        case .branch: result.kind = branch
        case .arrayOfRange:
            if ranges { result = Shape(kind: .array, needsArrays: true) }
        case .area: result.kind = spec.name == "INDEX" && indexesOneCell(nodes, arguments[0]) ? .single : .area
        case .lookup: result.kind = looksUpOneCell(nodes) ? .single : .area
        }
        return result
    }

    /// INDEX 写明了第几行第几列（不是 0）的，就是一格。
    private static func indexesOneCell(_ nodes: [FormulaNode], _ source: Shape) -> Bool {
        func isZero(_ node: FormulaNode) -> Bool {
            switch node {
            case .number(let value): value == 0
            case .missing: true
            case .unaryPlus(let operand), .negate(let operand): isZero(operand)
            default: false
            }
        }
        if source.kind == .single { return true }
        guard !isZero(nodes[1]) else { return false }
        if nodes.count > 2 { return !isZero(nodes[2]) }
        guard case .reference(let reference) = nodes[0] else { return false }
        return reference.range.rowCount == 1 || reference.range.columnCount == 1
    }

    /// XLOOKUP 返回的区域和查找的区域一样是一行或一列时，查到的就是一格。
    private static func looksUpOneCell(_ nodes: [FormulaNode]) -> Bool {
        guard case .reference(let keys) = nodes[1], case .reference(let results) = nodes[2] else { return false }
        return keys.range.columnCount == 1 && results.range.columnCount == 1
            || keys.range.rowCount == 1 && results.range.rowCount == 1
    }
}
