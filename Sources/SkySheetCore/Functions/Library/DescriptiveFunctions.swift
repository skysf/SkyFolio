import Foundation

/// 统计函数里补的一批（2026-12-24）：第几大、分位数、离散程度、两列之间的关系。取数规则照 `Aggregate`。
enum DescriptiveFunctions {
    static let all: [FunctionSpec] = [
        FunctionSpec("LARGE", 2...2, takes: ParameterKinds(.range), { arguments throws(CellError) in
            try ranked(try listed(arguments), try arguments.number(1), largest: true)
        }),
        FunctionSpec("SMALL", 2...2, takes: ParameterKinds(.range), { arguments throws(CellError) in
            try ranked(try listed(arguments), try arguments.number(1), largest: false)
        }),
        quantile("PERCENTILE", parts: 1), quantile("PERCENTILE.INC", parts: 1), quantile("PERCENTILE.EXC", parts: 1, exclusive: true),
        quantile("QUARTILE", parts: 4), quantile("QUARTILE.INC", parts: 4), quantile("QUARTILE.EXC", parts: 4, exclusive: true),
        summary("MODE", mode), summary("MODE.SNGL", mode),
        summary("GEOMEAN") { numbers throws(CellError) in
            guard !numbers.isEmpty, numbers.allSatisfy({ $0 > 0 }) else { throw CellError.num }
            return exp(numbers.reduce(0) { $0 + log($1) } / Double(numbers.count))
        },
        summary("HARMEAN") { numbers throws(CellError) in
            guard !numbers.isEmpty, numbers.allSatisfy({ $0 > 0 }) else { throw CellError.num }
            return Double(numbers.count) / numbers.reduce(0) { $0 + 1 / $1 }
        },
        summary("AVEDEV") { numbers throws(CellError) in
            guard !numbers.isEmpty else { throw CellError.num }
            let mean = numbers.reduce(0, +) / Double(numbers.count)
            return numbers.reduce(0) { $0 + abs($1 - mean) } / Double(numbers.count)
        },
        summary("DEVSQ") { numbers throws(CellError) in
            guard !numbers.isEmpty else { throw CellError.num }
            let mean = numbers.reduce(0, +) / Double(numbers.count)
            return numbers.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
        },
        FunctionSpec("COUNTBLANK", 1...1, takes: .ranges, { arguments throws(CellError) in
            guard let area = arguments.area(0) else { throw CellError.value }
            let filled = arguments.context.entries(in: area).count { $0.value != .text("") }
            return .number(Decimal(area.range.rowCount * area.range.columnCount - filled))
        }),
        FunctionSpec("AVERAGEA", 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in
            let numbers = try counted(arguments)
            guard !numbers.isEmpty else { throw CellError.div0 }
            return .number(try Operators.checked(numbers.reduce(0, +) / Decimal(numbers.count)))
        }),
        FunctionSpec("MAXA", 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in .number(try counted(arguments).max() ?? 0) }),
        FunctionSpec("MINA", 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in .number(try counted(arguments).min() ?? 0) }),
        related("CORREL", correlation), related("PEARSON", correlation),
        related("RSQ") { moments throws(CellError) in
            let r = try correlation(moments)
            return r * r
        },
        related("SLOPE", slope),
        related("INTERCEPT") { moments throws(CellError) in moments.meanX - (try slope(moments)) * moments.meanY },
        forecast("FORECAST"), forecast("FORECAST.LINEAR"),
        FunctionSpec("RANK.AVG", 2...3, takes: ParameterKinds(.value, .range), { arguments throws(CellError) in
            let target = try arguments.number(0)
            let numbers = try arguments.grid(1).values.compactMap(\.number)
            let same = numbers.count { $0 == target }
            guard same > 0 else { throw CellError.na }
            let ascending = try arguments.number(2, default: 0) != 0
            let ahead = numbers.count { ascending ? $0 < target : $0 > target }
            return .number(Decimal(ahead) + Decimal(same + 1) / 2)
        }),
    ]

    static func ranked(_ numbers: [Decimal], _ position: Decimal, largest: Bool) throws(CellError) -> CellValue {
        let sorted = numbers.sorted()
        // 第几个给了小数：LARGE 进一，SMALL 舍掉，都不能小于 1。Excel 就是这样。
        guard position >= 1, let position = DecimalMath.int(largest ? -DecimalMath.floor(-position) : DecimalMath.floor(position)),
              sorted.indices.contains(position - 1) else { throw CellError.num }
        return .number(largest ? sorted[sorted.count - position] : sorted[position - 1])
    }

    /// 只看第一个参数里的数。
    private static func listed(_ arguments: FunctionArguments) throws(CellError) -> [Decimal] {
        var numbers: [Decimal] = []
        if case .value(let value) = arguments[0] { return [try Coercion.number(value, system: arguments.context.dateSystem)] }
        for value in try arguments.grid(0).values {
            if case .error(let error) = value { throw error }
            if let number = value.number { numbers.append(number) }
        }
        guard !numbers.isEmpty else { throw CellError.num }
        return numbers
    }

    private static func quantile(_ name: String, parts: Int, exclusive: Bool = false) -> FunctionSpec {
        FunctionSpec(name, 2...2, takes: ParameterKinds(.range), { arguments throws(CellError) in
            let part = parts == 1 ? try arguments.number(1) : Decimal(try arguments.integer(1))
            return try quantile(try listed(arguments), part / Decimal(parts), exclusive: exclusive)
        })
    }

    /// 从小到大排好，落在两个数中间的按比例取。含端点的（INC）第一个数是 0、最后一个是 1；不含的（EXC）两头各让出一格。
    static func quantile(_ numbers: [Decimal], _ part: Decimal, exclusive: Bool) throws(CellError) -> CellValue {
        let sorted = numbers.sorted()
        guard !sorted.isEmpty, part >= 0, part <= 1 else { throw CellError.num }
        let position = exclusive ? part * Decimal(sorted.count + 1) - 1 : part * Decimal(sorted.count - 1)
        guard position >= 0, position <= Decimal(sorted.count - 1) else { throw CellError.num }
        let index = DecimalMath.int(DecimalMath.floor(position)) ?? 0
        guard index + 1 < sorted.count else { return .number(sorted[sorted.count - 1]) }
        return .number(sorted[index] + (sorted[index + 1] - sorted[index]) * (position - Decimal(index)))
    }

    private static func summary(_ name: String, _ body: @escaping @Sendable ([Double]) throws(CellError) -> Double) -> FunctionSpec {
        FunctionSpec(name, 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in
            try NumericFunctions.result(try body(try Aggregate(arguments).numbers().map(DecimalMath.double)))
        })
    }

    /// 出现最多的，一样多取最先出现的；没有重复的是 #N/A。
    static func mode(_ numbers: [Double]) throws(CellError) -> Double {
        var counts: [Double: Int] = [:]
        for number in numbers { counts[number, default: 0] += 1 }
        guard let most = counts.values.max(), most > 1, let first = numbers.first(where: { counts[$0] == most }) else { throw CellError.na }
        return first
    }

    /// AVERAGEA 这几个：引用里的逻辑值算 1 / 0，文字算 0。
    private static func counted(_ arguments: FunctionArguments) throws(CellError) -> [Decimal] {
        var result: [Decimal] = []
        for index in 0..<arguments.count {
            let values: [CellValue]
            switch arguments[index] {
            case .missing: values = [.number(0)]
            case .value(let value):
                result.append(try Coercion.number(value))
                continue
            case .area(let area): values = arguments.context.entries(in: area).map(\.value)
            case .array(let grid): values = grid.values.filter { $0 != .empty }
            }
            for value in values {
                if case .text = value { result.append(0) } else { result.append(try Coercion.number(value)) }
            }
        }
        return result
    }

    // MARK: - 两列之间

    private struct Moments {
        var count = 0.0, meanX = 0.0, meanY = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
    }

    /// 两列对应位置都是数的才算；大小不一样是 #N/A。
    private static func moments(_ x: Grid, _ y: Grid) throws(CellError) -> Moments {
        guard x.values.count == y.values.count else { throw CellError.na }
        var pairs: [(Double, Double)] = []
        for (a, b) in zip(x.values, y.values) {
            if case .error(let error) = a { throw error }
            if case .error(let error) = b { throw error }
            if let a = a.number, let b = b.number { pairs.append((DecimalMath.double(a), DecimalMath.double(b))) }
        }
        guard !pairs.isEmpty else { throw CellError.div0 }
        var result = Moments(count: Double(pairs.count))
        result.meanX = pairs.reduce(0) { $0 + $1.0 } / result.count
        result.meanY = pairs.reduce(0) { $0 + $1.1 } / result.count
        for (a, b) in pairs {
            result.xx += (a - result.meanX) * (a - result.meanX)
            result.yy += (b - result.meanY) * (b - result.meanY)
            result.xy += (a - result.meanX) * (b - result.meanY)
        }
        return result
    }

    private static func related(_ name: String, _ body: @escaping @Sendable (Moments) throws(CellError) -> Double) -> FunctionSpec {
        FunctionSpec(name, 2...2, takes: .ranges, { arguments throws(CellError) in
            try NumericFunctions.result(try body(try moments(try arguments.matrix(0), try arguments.matrix(1))))
        })
    }

    private static func correlation(_ moments: Moments) throws(CellError) -> Double {
        guard moments.xx > 0, moments.yy > 0 else { throw CellError.div0 }
        return moments.xy / (moments.xx * moments.yy).squareRoot()
    }

    /// SLOPE(y, x)：第一列是 y。
    private static func slope(_ moments: Moments) throws(CellError) -> Double {
        guard moments.yy > 0 else { throw CellError.div0 }
        return moments.xy / moments.yy
    }

    private static func forecast(_ name: String) -> FunctionSpec {
        FunctionSpec(name, 3...3, takes: ParameterKinds(.value, .range, .range), { arguments throws(CellError) in
            let point = try arguments.double(0)
            let moments = try moments(try arguments.matrix(1), try arguments.matrix(2))
            return try NumericFunctions.result(moments.meanX + (try slope(moments)) * (point - moments.meanY))
        })
    }
}
