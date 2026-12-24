import Foundation

/// 直接检查值的类型，避免普通函数的数字转换把 "50"、TRUE 和空格都当成数字。
enum InformationFunctions {
    static let all: [FunctionSpec] = [
        test("ISNUMBER") { $0.number != nil },
        test("ISTEXT", isText),
        test("ISNONTEXT") { !isText($0) },
        test("ISBLANK") { $0.isEmpty },
        test("ISLOGICAL") { if case .bool = $0 { true } else { false } },
        test("ISERROR") { if case .error = $0 { true } else { false } },
        test("ISERR") { if case .error(let error) = $0 { error != .na } else { false } },
        test("ISNA") { $0 == .error(.na) },
        FunctionSpec("NA", 0...0, { _ throws(CellError) in throw CellError.na }),
        FunctionSpec("N", 1...1, { arguments throws(CellError) in
            switch arguments.scalar(0) {
            case .number(let number): return .number(number)
            case .bool(let flag): return .number(flag ? 1 : 0)
            case .error(let error): throw error
            case .text, .empty: return .number(0)
            }
        }),
        parity("ISEVEN", odd: false), parity("ISODD", odd: true),
        FunctionSpec("ISREF", 1...1, takes: .ranges, { arguments in
            if case .area = arguments[0] { return .bool(true) }
            return .bool(false)
        }),
        FunctionSpec("ISFORMULA", 1...1, takes: ParameterKinds(.position), { arguments throws(CellError) in
            guard let area = arguments.area(0) else { throw CellError.value }
            return .bool(arguments.context.hasFormula(sheet: area.sheet, at: area.range.start))
        }),
        FunctionSpec("TYPE", 1...1, takes: .ranges, { arguments in
            if case .array = arguments[0] { return .number(64) }
            if let area = arguments.area(0), area.range.start != area.range.end { return .number(64) }
            switch arguments.scalar(0) {
            case .number, .empty: return .number(1)
            case .text: return .number(2)
            case .bool: return .number(4)
            case .error: return .number(16)
            }
        }),
        FunctionSpec("ERROR.TYPE", 1...1, { arguments throws(CellError) in
            let codes: [CellError] = [.null, .div0, .value, .ref, .name, .num, .na, .other("#GETTING_DATA"), .other("#SPILL!"),
                                      .other("#CONNECT!"), .other("#BLOCKED!"), .other("#UNKNOWN!"), .other("#FIELD!"), .other("#CALC!")]
            guard case .error(let error) = arguments.scalar(0), let index = codes.firstIndex(of: error) else { throw CellError.na }
            return .number(Decimal(index + 1))
        }),
        FunctionSpec("SHEET", 0...1, takes: ParameterKinds(.position), { arguments throws(CellError) in
            guard arguments.count > 0, !arguments.isOmitted(0) else { return .number(Decimal(arguments.context.currentSheet + 1)) }
            switch arguments[0] {
            case .area(let area): return .number(Decimal(area.sheet + 1))
            case .value(.text(let name)):
                guard let index = arguments.context.sheetIndex(named: name) else { throw CellError.na }
                return .number(Decimal(index + 1))
            case .value(.error(let error)): throw error
            default: throw CellError.na
            }
        }),
        FunctionSpec("SHEETS", 0...1, takes: ParameterKinds(.position), { arguments throws(CellError) in
            guard arguments.count > 0 else { return .number(Decimal(arguments.context.sheetCount)) }
            guard arguments.area(0) != nil else { throw CellError.na }
            return .number(1)
        }),
    ]

    /// ISEVEN、ISODD 只看整数部分；不是数的报错，不当成 FALSE。
    private static func parity(_ name: String, odd: Bool) -> FunctionSpec {
        FunctionSpec(name, 1...1, { arguments throws(CellError) in
            if case .bool = arguments.scalar(0) { throw CellError.value }
            let half = DecimalMath.truncate(try arguments.number(0)) / 2
            return .bool(DecimalMath.isInteger(half) != odd)
        })
    }

    private static func isText(_ value: CellValue) -> Bool {
        if case .text = value { return true }
        return false
    }

    private static func test(_ name: String, _ predicate: @escaping @Sendable (CellValue) -> Bool) -> FunctionSpec {
        FunctionSpec(name, 1...1, { .bool(predicate($0.scalar(0))) })
    }
}
