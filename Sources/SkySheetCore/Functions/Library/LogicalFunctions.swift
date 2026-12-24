import Foundation

enum LogicalFunctions {
    static let all: [FunctionSpec] = [
        FunctionSpec("IF", 1...3, takes: ParameterKinds(.value, .branch, .branch), returns: .branch, ifThenElse),
        FunctionSpec("AND", 1...FunctionSpec.many, takes: .ranges, all),
        FunctionSpec("OR", 1...FunctionSpec.many, takes: .ranges, any),
        FunctionSpec("XOR", 1...FunctionSpec.many, takes: .ranges, exclusive),
        FunctionSpec("NOT", 1...1, not),
        FunctionSpec("TRUE", 0...0, { _ in .bool(true) }),
        FunctionSpec("FALSE", 0...0, { _ in .bool(false) }),
        FunctionSpec("IFERROR", 2...2, takes: ParameterKinds(.value, .branch), returns: .branch, ifError),
        FunctionSpec("IFNA", 2...2, takes: ParameterKinds(.value, .branch), returns: .branch, ifNA),
        FunctionSpec("IFS", 2...FunctionSpec.many, takes: ParameterKinds(repeating: [.value, .branch]), returns: .branch, ifs, pairedAfter: 0),
        FunctionSpec("SWITCH", 3...254, takes: ParameterKinds(.value, repeating: [.value, .branch]), returns: .branch, switchValue),
        FunctionSpec("CHOOSE", 2...FunctionSpec.many, takes: ParameterKinds(.value, repeating: [.branch]), returns: .branch, choose),
    ]

    /// IF(条件, [真], [假])。参数写了但空着算 0；「假」干脆没写时返回 FALSE。和 Excel 一样。
    private static func ifThenElse(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let condition = try Coercion.bool(arguments.scalar(0))
        let branch = condition ? 1 : 2
        guard branch < arguments.count else { return .value(.bool(condition)) }
        return arguments.isOmitted(branch) ? .value(.number(0)) : arguments[branch]
    }

    /// CHOOSE(第几个, 值1, 值2, …)：从 1 数起，小数舍掉。
    private static func choose(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let position = try arguments.integer(0)
        guard position >= 1, position < arguments.count else { throw CellError.value }
        return arguments.isOmitted(position) ? .value(.number(0)) : arguments[position]
    }

    private static func all(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .bool(try logicals(arguments).allSatisfy { $0 })
    }

    private static func any(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .bool(try logicals(arguments).contains(true))
    }

    private static func exclusive(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .bool(!(try logicals(arguments).count { $0 }).isMultiple(of: 2))
    }

    private static func not(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .bool(!(try Coercion.bool(arguments.scalar(0))))
    }

    private static func ifError(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let value = arguments.scalar(0)
        if case .error = value { return arguments[1] }
        return .value(value)
    }

    private static func ifNA(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let value = arguments.scalar(0)
        if value == .error(.na) { return arguments.isOmitted(1) ? .value(.number(0)) : arguments[1] }
        return .value(value)
    }

    private static func switchValue(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let expression = arguments.scalar(0)
        if case .error(let error) = expression { throw error }
        // 表达式加上成对的参数是奇数个，多出的最后一项才是默认值。
        var selected = arguments.count.isMultiple(of: 2) ? arguments.count - 1 : nil
        cases: for index in stride(from: 1, to: arguments.count - 1, by: 2) {
            switch Operators.apply(.equal, expression, arguments.scalar(index)) {
            case .bool(true):
                selected = index + 1
                break cases
            case .error(let error): throw error
            default: continue
            }
        }
        guard let selected else { throw CellError.na }
        return arguments.scalar(selected) == .empty ? .value(.number(0)) : arguments[selected]
    }

    /// IFS(条件1, 值1, 条件2, 值2, …)：第一个成立的条件对应的值；都不成立是 #N/A。
    private static func ifs(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        for index in stride(from: 0, to: arguments.count, by: 2) {
            if try Coercion.bool(arguments.scalar(index)) { return arguments[index + 1] }
        }
        throw CellError.na
    }

    /// AND / OR 取逻辑值：引用里只认逻辑值和数字（文字、空格子跳过）；直接写的文字只认 "TRUE" / "FALSE"。
    /// 一个逻辑值都没有是 #VALUE!。
    private static func logicals(_ arguments: FunctionArguments) throws(CellError) -> [Bool] {
        var result: [Bool] = []
        func add(_ values: some Sequence<CellValue>) throws(CellError) {
            for value in values {
                switch value {
                case .bool(let flag): result.append(flag)
                case .number(let number): result.append(number != 0)
                case .error(let error): throw error
                default: continue
                }
            }
        }
        for argument in arguments.values {
            switch argument {
            case .missing:
                result.append(false)
            case .value(let value):
                // 直接写的文字只认 "TRUE" / "FALSE"，别的跳过，和引用里的一样。
                if case .text(let text) = value, !["TRUE", "FALSE"].contains(text.uppercased()) { continue }
                if value != .empty { result.append(try Coercion.bool(value)) }
            case .area(let area): try add(arguments.context.entries(in: area).lazy.map(\.value))
            case .array(let grid): try add(grid.values)
            }
        }
        guard !result.isEmpty else { throw CellError.value }
        return result
    }
}
