import Foundation

/// 求和、平均、最值、计数。取数规则都在 `Aggregate` 里（设计 5.2 节）。
enum StatisticalFunctions {
    static let all: [FunctionSpec] = [
        summarySpec("SUM", .sum),
        summarySpec("AVERAGE", .average),
        summarySpec("MIN", .minimum),
        summarySpec("MAX", .maximum),
        summarySpec("COUNT", .count),
        summarySpec("COUNTA", .countNonEmpty),
        summarySpec("PRODUCT", .product),
        summarySpec("STDEV", .sampleDeviation), summarySpec("STDEV.S", .sampleDeviation),
        summarySpec("STDEVP", .populationDeviation), summarySpec("STDEV.P", .populationDeviation),
        summarySpec("VAR", .sampleVariance), summarySpec("VAR.S", .sampleVariance),
        summarySpec("VARP", .populationVariance), summarySpec("VAR.P", .populationVariance),
        FunctionSpec("MEDIAN", 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in
            try median(try Aggregate(arguments).numbers())
        }),
        FunctionSpec("SUBTOTAL", 2...FunctionSpec.many, takes: ParameterKinds(.value, repeating: [.range]), subtotal),
        FunctionSpec("SUMPRODUCT", 1...FunctionSpec.many, takes: .arrays, sumProduct),
        FunctionSpec("RANK", 2...3, takes: ParameterKinds(.value, .range), rank),
        FunctionSpec("RANK.EQ", 2...3, takes: ParameterKinds(.value, .range), rank),
    ]

    private static func summarySpec(_ name: String, _ operation: Summary) -> FunctionSpec {
        FunctionSpec(name, 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in
            try summarize(operation, Aggregate(arguments))
        })
    }

    /// 编号就是 SUBTOTAL 的 1–11，普通聚合和小计共用同一个计算。
    enum Summary: Int, Sendable {
        case average = 1, count, countNonEmpty, maximum, minimum, product
        case sampleDeviation, populationDeviation, sum, sampleVariance, populationVariance
    }

    private static func summarize(_ operation: Summary, _ inputs: Aggregate) throws(CellError) -> CellValue {
        switch operation {
        case .count: return .number(Decimal(inputs.countNumbers()))
        case .countNonEmpty: return .number(Decimal(inputs.countNonEmpty()))
        default: return try summarize(operation, try inputs.numbers())
        }
    }

    static func summarize(_ operation: Summary, _ numbers: [Decimal]) throws(CellError) -> CellValue {
        switch operation {
        case .count, .countNonEmpty: return .number(Decimal(numbers.count))
        case .sum: return .number(try Operators.checked(numbers.reduce(0, +)))
        case .average:
            guard !numbers.isEmpty else { throw CellError.div0 }
            return .number(try Operators.checked(numbers.reduce(0, +) / Decimal(numbers.count)))
        case .minimum: return .number(numbers.min() ?? 0)
        case .maximum: return .number(numbers.max() ?? 0)
        case .product:
            return .number(try Operators.checked(numbers.isEmpty ? 0 : numbers.reduce(1, *)))
        case .sampleDeviation, .sampleVariance:
            return try dispersion(numbers, sample: true, standardDeviation: operation == .sampleDeviation)
        case .populationDeviation, .populationVariance:
            return try dispersion(numbers, sample: false, standardDeviation: operation == .populationDeviation)
        }
    }

    static func median(_ unsorted: [Decimal]) throws(CellError) -> CellValue {
        let numbers = unsorted.sorted()
        guard !numbers.isEmpty else { throw CellError.num }
        let middle = numbers.count / 2
        if !numbers.count.isMultiple(of: 2) { return .number(numbers[middle]) }
        let lower = numbers[middle - 1]
        let upper = numbers[middle]
        // 同号大数先减半可避开加法溢出；两个相同的极值直接取原值，避免两次舍入。
        // 用乘法减半，Decimal 的除法会把有些可表示的极小数也算成 NaN。
        var result = lower
        if lower != upper {
            let half: Decimal = 0.5
            let sum = lower + upper
            result = sum.isNaN ? lower * half + upper * half : sum * half
        }
        return .number(try Operators.checked(result))
    }

    private static func subtotal(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        guard let code = DecimalMath.int(try arguments.number(0)) else { throw CellError.value }
        let ignoreHiddenRows = code >= 101
        guard let operation = Summary(rawValue: ignoreHiddenRows ? code - 100 : code) else { throw CellError.value }
        for index in 1..<arguments.count {
            switch arguments[index] {
            case .area(let area): try arguments.context.validateSubtotal(in: area, ignoreHiddenRows: ignoreHiddenRows)
            case .value(.error(let error)): throw error
            default: throw CellError.value
            }
        }
        return try summarize(operation, Aggregate(arguments, from: 1, filter: .subtotal(ignoreHiddenRows: ignoreHiddenRows)))
    }

    private static func dispersion(_ numbers: [Decimal], sample: Bool, standardDeviation: Bool) throws(CellError) -> CellValue {
        let divisor = numbers.count - (sample ? 1 : 0)
        guard divisor > 0 else { throw CellError.div0 }
        let origin = numbers[0]
        // 先平移再转成 Double，保留大数之间的小差值。平方前缩放，避免中间结果溢出。
        let offsets = numbers.map { number in
            let offset = number - origin
            return offset.isNaN ? DecimalMath.double(number) - DecimalMath.double(origin) : DecimalMath.double(offset)
        }
        let mean = offsets.reduce(0, +) / Double(offsets.count)
        let deviations = offsets.lazy.map { $0 - mean }
        let scale = deviations.lazy.map(abs).max() ?? 0
        guard scale != 0 else { return .number(0) }
        let squared = deviations.reduce(0.0) { total, deviation in
            let scaled = deviation / scale
            return total + scaled * scaled
        }
        let variance = squared / Double(divisor)
        let result = standardDeviation ? sqrt(variance) * scale : variance * scale * scale
        guard let decimal = DecimalMath.decimal(result) else { throw CellError.num }
        return .number(try Operators.checked(decimal))
    }

    /// 几块一样大的区域对应位置相乘再求和。不是数字的格子按 0 算；大小不一样是 #VALUE!。
    private static func sumProduct(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        // 全是区域时裁掉没有内容的尾部；有一个是算出来的数组，就都按原来的大小取，长短才对得上。
        var computed = false
        for index in 0..<arguments.count {
            if case .array = arguments[index] { computed = true }
        }
        var grids: [Grid] = []
        for index in 0..<arguments.count {
            grids.append(computed ? try arguments.matrix(index) : try arguments.grid(index))
        }
        guard let first = grids.first, grids.allSatisfy({ $0.rows == first.rows && $0.columns == first.columns }) else {
            throw CellError.value
        }
        var total: Decimal = 0
        for position in 0..<first.values.count {
            var term: Decimal = 1
            for grid in grids {
                switch grid.values[position] {
                case .number(let number): term *= number
                case .error(let error): throw error
                default: term = 0
                }
            }
            total += term
        }
        return .number(try Operators.checked(total))
    }

    /// RANK(数, 区域, [顺序=0])：在区域的数里排第几，0 从大到小、非 0 从小到大；一样大的同名次。按精确的值比，
    /// 不像 COUNTIF(">"&H2) 要先把数变成 15 位的文字（2026-10-09 端到端时 AI 用 COUNTIF 排名差了一位，所以补上）。
    private static func rank(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let target = try arguments.number(0)
        let numbers = try arguments.grid(1).values.compactMap { value -> Decimal? in
            if case .number(let number) = value { return number }
            return nil
        }
        guard numbers.contains(target) else { throw CellError.na }
        let ascending = try arguments.number(2, default: 0) != 0
        return .number(Decimal(numbers.filter { ascending ? $0 < target : $0 > target }.count + 1))
    }
}
