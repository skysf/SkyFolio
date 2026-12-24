import Foundation

/// 数学函数里补的一批（2026-12-24）：取整、对数、三角、整除、随机数。加减乘除和取整用 Decimal 精确算，超越函数用 Double（设计 5.4 节）。
enum NumericFunctions {
    static let all: [FunctionSpec] = [
        exact("SIGN") { $0 > 0 ? 1 : $0 < 0 ? -1 : 0 },
        exact("EVEN") { roundedUp($0, toMultipleOf: 2) },
        exact("ODD") { number in
            let result = roundedUp(max(abs(number) - 1, 0), toMultipleOf: 2) + 1
            return number < 0 ? -result : result
        },
        real("EXP", exp), real("LN") { $0 > 0 ? log($0) : nil }, real("LOG10") { $0 > 0 ? log10($0) : nil },
        real("SIN", sin), real("COS", cos), real("TAN", tan), real("SINH", sinh), real("COSH", cosh), real("TANH", tanh),
        real("ASIN") { abs($0) <= 1 ? asin($0) : nil }, real("ACOS") { abs($0) <= 1 ? acos($0) : nil }, real("ATAN", atan),
        real("RADIANS") { $0 * .pi / 180 }, real("DEGREES") { $0 * 180 / .pi },
        FunctionSpec("PI", 0...0, { arguments throws(CellError) in try result(.pi) }),
        FunctionSpec("ATAN2", 2...2, { arguments throws(CellError) in
            let x = try arguments.double(0), y = try arguments.double(1)
            guard x != 0 || y != 0 else { throw CellError.div0 }
            return try result(atan2(y, x))
        }),
        FunctionSpec("LOG", 1...2, logarithm),
        FunctionSpec("TRUNC", 1...2, { arguments throws(CellError) in
            .number(DecimalMath.truncate(try arguments.number(0), scale: try arguments.integer(1, default: 0)))
        }),
        FunctionSpec("QUOTIENT", 2...2, { arguments throws(CellError) in
            let number = try arguments.number(0), divisor = try arguments.number(1)
            guard divisor != 0 else { throw CellError.div0 }
            return .number(DecimalMath.truncate(number / divisor))
        }),
        FunctionSpec("MROUND", 2...2, multiple),
        FunctionSpec("CEILING", 2...2, { arguments throws(CellError) in try stepped(arguments, up: true) }),
        FunctionSpec("FLOOR", 2...2, { arguments throws(CellError) in try stepped(arguments, up: false) }),
        FunctionSpec("CEILING.MATH", 1...3, { arguments throws(CellError) in try mathStepped(arguments, up: true) }),
        FunctionSpec("FLOOR.MATH", 1...3, { arguments throws(CellError) in try mathStepped(arguments, up: false) }),
        FunctionSpec("GCD", 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in
            .number(Decimal(try wholeNumbers(arguments).reduce(0, divisor)))
        }),
        FunctionSpec("LCM", 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in
            var result = 1
            let numbers = try wholeNumbers(arguments)
            for number in numbers {
                guard number != 0 else { return .number(0) }
                let (product, overflow) = (result / divisor(result, number)).multipliedReportingOverflow(by: number)
                guard !overflow, product < wholeLimit else { throw CellError.num }
                result = product
            }
            return .number(Decimal(numbers.isEmpty ? 0 : result))
        }),
        FunctionSpec("FACT", 1...1, { arguments throws(CellError) in
            let number = try arguments.integer(0)
            guard (0...170).contains(number) else { throw CellError.num }
            return .number(try Operators.checked((1...max(number, 1)).reduce(Decimal(1)) { $0 * Decimal($1) }))
        }),
        FunctionSpec("COMBIN", 2...2, { arguments throws(CellError) in
            let total = try arguments.integer(0), chosen = try arguments.integer(1)
            guard chosen >= 0, total >= chosen else { throw CellError.num }
            let steps = min(chosen, total - chosen)
            guard steps <= 100_000 else { throw CellError.num }
            // 每乘一步都整除得开，不会带出小数。
            var result: Decimal = 1
            for step in 0..<steps { result = try Operators.checked(result * Decimal(total - step) / Decimal(step + 1)) }
            return .number(DecimalMath.round(result, scale: 0))
        }),
        FunctionSpec("SUMSQ", 1...FunctionSpec.many, takes: .ranges, { arguments throws(CellError) in
            .number(try Operators.checked(try Aggregate(arguments).numbers().reduce(0) { $0 + $1 * $1 }))
        }),
        FunctionSpec("RAND", 0...0, { _ in .number(DecimalMath.decimal(Double.random(in: 0..<1)) ?? 0) }),
        FunctionSpec("RANDBETWEEN", 2...2, { arguments throws(CellError) in
            let low = try arguments.number(0), high = try arguments.number(1)
            return .number(try random(from: low, to: high, whole: true))
        }),
        FunctionSpec("RANDARRAY", 0...5, returns: .array, { arguments throws(CellError) in
            let low = try arguments.number(2, default: 0), high = try arguments.number(3, default: 1)
            let whole = try arguments.bool(4, default: false)
            guard low <= high else { throw CellError.value }
            return .array(try Grid(rows: try arguments.integer(0, default: 1), columns: try arguments.integer(1, default: 1)) {
                _, _ throws(CellError) in .number(try random(from: low, to: high, whole: whole))
            })
        }),
    ]

    private static func exact(_ name: String, _ body: @escaping @Sendable (Decimal) -> Decimal) -> FunctionSpec {
        FunctionSpec(name, 1...1, { arguments throws(CellError) in .number(body(try arguments.number(0))) })
    }

    /// 返回 nil 是定义域以外，报 #NUM!。
    private static func real(_ name: String, _ body: @escaping @Sendable (Double) -> Double?) -> FunctionSpec {
        FunctionSpec(name, 1...1, { arguments throws(CellError) in
            guard let value = body(try arguments.double(0)) else { throw CellError.num }
            return try result(value)
        })
    }

    static func result(_ value: Double) throws(CellError) -> CellValue {
        guard let number = DecimalMath.decimal(value) else { throw CellError.num }
        return .number(number)
    }

    /// 以 2、10 为底有专门的算法，LOG(8,2) 才正好是 3。
    private static func logarithm(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let number = try arguments.double(0), base = try arguments.double(1, default: 10)
        guard number > 0, base > 0 else { throw CellError.num }
        guard base != 1 else { throw CellError.div0 }
        return try result(base == 10 ? log10(number) : base == 2 ? log2(number) : log(number) / log(base))
    }

    /// 离零最远的那个倍数。
    private static func roundedUp(_ number: Decimal, toMultipleOf step: Decimal) -> Decimal {
        DecimalMath.roundAwayFromZero(number / step) * step
    }

    /// MROUND：最接近的倍数，正好在中间就离零远一点；两个参数一正一负是 #NUM!。
    private static func multiple(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let number = try arguments.number(0), step = try arguments.number(1)
        guard number != 0, step != 0 else { return .number(0) }
        guard (number > 0) == (step > 0) else { throw CellError.num }
        return .number(try Operators.checked(DecimalMath.round(number / step, scale: 0) * step))
    }

    /// CEILING / FLOOR(数, 步长)：正数配负步长是 #NUM!；两个都是负的时方向反过来（离零远 / 近）。
    private static func stepped(_ arguments: FunctionArguments, up: Bool) throws(CellError) -> CellValue {
        let number = try arguments.number(0), step = try arguments.number(1)
        guard number != 0 else { return .number(0) }
        guard step != 0 else {
            guard up else { throw CellError.div0 }
            return .number(0)
        }
        guard number < 0 || step > 0 else { throw CellError.num }
        let ratio = number / step
        return .number(try Operators.checked((up ? -DecimalMath.floor(-ratio) : DecimalMath.floor(ratio)) * step))
    }

    /// CEILING.MATH / FLOOR.MATH(数, [步长=1], [方式=0])：步长不看正负；方式不是 0 时负数往反方向取。
    private static func mathStepped(_ arguments: FunctionArguments, up: Bool) throws(CellError) -> CellValue {
        let number = try arguments.number(0)
        let step = abs(try arguments.number(1, default: 1))
        guard step != 0, number != 0 else { return .number(0) }
        let mode = try arguments.number(2, default: 0)
        let flipped = number < 0 && mode != 0
        let ratio = number / step
        return .number(try Operators.checked((up != flipped ? -DecimalMath.floor(-ratio) : DecimalMath.floor(ratio)) * step))
    }

    /// Excel 的整数函数只认 2^53 以内的数。
    private static let wholeLimit = 1 << 53

    private static func wholeNumbers(_ arguments: FunctionArguments) throws(CellError) -> [Int] {
        var values: [CellValue] = []
        for index in 0..<arguments.count { values += try arguments.matrix(index).values }
        var result: [Int] = []
        for value in values where value != .empty {
            if case .bool = value { throw CellError.value }
            let number = try Coercion.number(value, system: arguments.context.dateSystem)
            guard number >= 0, let whole = DecimalMath.int(DecimalMath.truncate(number)), whole < wholeLimit else { throw CellError.num }
            result.append(whole)
        }
        return result
    }

    private static func divisor(_ a: Int, _ b: Int) -> Int {
        var (a, b) = (a, b)
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }

    private static func random(from low: Decimal, to high: Decimal, whole: Bool) throws(CellError) -> Decimal {
        guard whole else {
            return low + (high - low) * (DecimalMath.decimal(Double.random(in: 0..<1)) ?? 0)
        }
        guard let first = DecimalMath.int(-DecimalMath.floor(-low)), let last = DecimalMath.int(DecimalMath.floor(high)), first <= last
        else { throw CellError.num }
        return Decimal(Int.random(in: first...last))
    }
}
