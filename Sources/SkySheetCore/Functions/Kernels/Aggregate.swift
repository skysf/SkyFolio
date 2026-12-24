import Foundation

/// 聚合函数怎么取数（Excel 的规则，SUM、AVERAGE、MIN、MAX、PRODUCT 共用；NPV 跳过直接给的逻辑值）：
/// - 引用里的格子、数组里的值：只认数字；文字、逻辑值、空格子跳过；错误往上传。
/// - 直接写的参数：数字照算；TRUE / FALSE 算 1 / 0；能转成数字的文字算数字，转不了报 #VALUE!；空着的参数算 0。
struct Aggregate {
    private let arguments: FunctionArguments
    private let first: Int
    private let filter: AreaEntryFilter

    init(_ arguments: FunctionArguments, from first: Int = 0, filter: AreaEntryFilter = .all) {
        self.arguments = arguments
        self.first = first
        self.filter = filter
    }

    func numbers(includeDirectBooleans: Bool = true) throws(CellError) -> [Decimal] {
        var result: [Decimal] = []
        for index in first..<arguments.count {
            switch arguments[index] {
            case .missing:
                result.append(0)
            case .value(let value):
                switch value {
                case .number(let number): result.append(number)
                case .bool(let flag): if includeDirectBooleans { result.append(flag ? 1 : 0) }
                case .empty: result.append(0)
                case .error(let error): throw error
                case .text: result.append(try Coercion.number(value, system: arguments.context.dateSystem))
                }
            case .area(let area):
                try Self.add(arguments.context.entries(in: area, filter: filter).lazy.map(\.value), to: &result)
            case .array(let grid):
                try Self.add(grid.values, to: &result)
            }
        }
        return result
    }

    private static func add(_ values: some Sequence<CellValue>, to result: inout [Decimal]) throws(CellError) {
        for value in values {
            switch value {
            case .number(let number): result.append(number)
            case .error(let error): throw error
            default: continue
            }
        }
    }

    /// COUNT：数「数字」。引用里只数数字；直接写的参数里逻辑值和像数字的文字也算。错误不报、不数。
    func countNumbers() -> Int {
        var count = 0
        for index in first..<arguments.count {
            switch arguments[index] {
            case .missing:
                continue
            case .value(let value):
                switch value {
                case .number, .bool: count += 1
                case .text(let text): count += DecimalMath.parse(text) == nil ? 0 : 1
                case .empty, .error: continue
                }
            case .area(let area):
                for (_, value) in arguments.context.entries(in: area, filter: filter) where value.number != nil { count += 1 }
            case .array(let grid): count += grid.values.count { $0.number != nil }
            }
        }
        return count
    }

    /// COUNTA：数「不是空的」，错误、空文字（公式返回的 ""）都算。
    func countNonEmpty() -> Int {
        var count = 0
        for index in first..<arguments.count {
            switch arguments[index] {
            case .missing: continue
            case .value(let value): count += value == .empty ? 0 : 1
            case .area(let area): count += arguments.context.entries(in: area, filter: filter).count
            case .array(let grid): count += grid.values.count { $0 != .empty }
            }
        }
        return count
    }
}
