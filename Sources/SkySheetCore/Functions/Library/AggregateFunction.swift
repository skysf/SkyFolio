import Foundation

/// AGGREGATE(编号, 选项, 引用或数组, …)：SUBTOTAL 的加强版，还能跳过错误值。
/// 1–13 是求和这类，14–19 是第几大、分位数，要多给一个 k，数据可以是算出来的数组。
enum AggregateFunction {
    static let spec = FunctionSpec("AGGREGATE", 3...253, takes: ParameterKinds(.value, .value, .array, repeating: [.range]), evaluate)

    private static func evaluate(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let code = try arguments.integer(0)
        let options = arguments.isOmitted(1) ? 0 : try arguments.integer(1)
        guard (1...19).contains(code), (0...7).contains(options) else { throw CellError.value }
        // 选项：0–3 不算嵌套的小计；1、3、5、7 不算藏着的行；2、3、6、7 不算错误值。
        let ignoresHidden = options & 1 == 1, ignoresErrors = options & 2 == 2, ignoresNested = options < 4
        let last = code >= 14 ? 2 : arguments.count - 1
        if code >= 14, arguments.count < 4 { throw CellError.value }
        var values: [CellValue] = []
        for index in 2...last {
            switch arguments[index] {
            case .area(let area):
                if ignoresNested { try arguments.context.validateSubtotal(in: area, ignoreHiddenRows: ignoresHidden) }
                let filter = AreaEntryFilter.aggregate(ignoreHiddenRows: ignoresHidden, ignoreNested: ignoresNested)
                values += arguments.context.entries(in: area, filter: filter).map(\.value)
            case .array(let grid) where code >= 14: values += grid.values
            case .value(.error(let error)): throw error
            default: throw CellError.value
            }
        }
        if ignoresErrors { values.removeAll { if case .error = $0 { true } else { false } } }
        if code == 2 { return .number(Decimal(values.count { $0.number != nil })) }
        if code == 3 { return .number(Decimal(values.count)) }
        var numbers: [Decimal] = []
        for value in values {
            if case .error(let error) = value { throw error }
            if let number = value.number { numbers.append(number) }
        }
        if let summary = StatisticalFunctions.Summary(rawValue: code) { return try StatisticalFunctions.summarize(summary, numbers) }
        switch code {
        case 12: return try StatisticalFunctions.median(numbers)
        case 13: return try NumericFunctions.result(try DescriptiveFunctions.mode(numbers.map(DecimalMath.double)))
        case 14, 15: return try DescriptiveFunctions.ranked(numbers, try arguments.number(3), largest: code == 14)
        case 16: return try DescriptiveFunctions.quantile(numbers, try arguments.number(3), exclusive: false)
        case 17: return try DescriptiveFunctions.quantile(numbers, Decimal(try arguments.integer(3)) / 4, exclusive: false)
        case 18: return try DescriptiveFunctions.quantile(numbers, try arguments.number(3), exclusive: true)
        default: return try DescriptiveFunctions.quantile(numbers, Decimal(try arguments.integer(3)) / 4, exclusive: true)
        }
    }
}
