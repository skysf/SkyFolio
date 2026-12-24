import Foundation

/// 公式的语法树。
indirect enum FormulaNode: Equatable, Sendable {
    case number(Decimal)
    case text(String)
    case bool(Bool)
    case error(CellError)
    /// 数组常量 {1,2;3,4}。
    case array(Grid)
    case reference(ReferenceToken)
    /// 表格引用。排计划时换成普通引用（ReferenceBinder），求值时见不到它。
    case structured(StructuredReference)
    /// 函数里空着的参数，如 PMT(r, n, pv, , 1) 的第 4 个。
    case missing
    case negate(FormulaNode)
    case unaryPlus(FormulaNode)
    case percent(FormulaNode)
    case binary(BinaryOperator, FormulaNode, FormulaNode)
    /// 函数调用。名字已经转成大写、去掉了 `_xlfn.` 这类前缀。
    case call(String, [FormulaNode])
    /// 定义的名称、单写的表格名字。和表格引用一样，排计划时换成它指的东西。
    case name(String)
    /// 引用和函数结果拼成的区域（A1:INDEX(…)）。
    case dynamicRange(FormulaNode, FormulaNode)
    /// LET 起的名字，和它们的值、最后要算的式子。由 ReferenceBinder 从 `LET(…)` 换来。
    case binding([String], [FormulaNode], FormulaNode)
    case variable(String)

    func containsCall(_ name: String) -> Bool {
        switch self {
        case .call(let function, let arguments): return function == name || arguments.contains { $0.containsCall(name) }
        case .negate(let operand), .unaryPlus(let operand), .percent(let operand): return operand.containsCall(name)
        case .binary(_, let left, let right), .dynamicRange(let left, let right):
            return left.containsCall(name) || right.containsCall(name)
        case .binding(_, let values, let body): return body.containsCall(name) || values.contains { $0.containsCall(name) }
        case .number, .text, .bool, .error, .array, .reference, .structured, .missing, .name, .variable: return false
        }
    }
}

enum BinaryOperator: String, Sendable {
    case add = "+", subtract = "-", multiply = "*", divide = "/", power = "^", concat = "&"
    case equal = "=", notEqual = "<>", less = "<", greater = ">", lessOrEqual = "<=", greaterOrEqual = ">="

    /// Excel 的优先级，从低到高：比较 < & < 加减 < 乘除 < 乘方。全部左结合（2^3^2 = 64）。
    var precedence: Int {
        switch self {
        case .equal, .notEqual, .less, .greater, .lessOrEqual, .greaterOrEqual: 1
        case .concat: 2
        case .add, .subtract: 3
        case .multiply, .divide: 4
        case .power: 5
        }
    }
}

/// 按优先级爬升解析。负号比 % 和 ^ 都高：-2^2 = 4，和 Excel 一样。
struct FormulaParser {
    private let tokens: [FormulaToken]
    private var position = 0

    static func parse(_ formula: String) throws(FormulaSyntaxError) -> FormulaNode {
        var parser = FormulaParser(tokens: try FormulaLexer.tokenize(formula))
        guard !parser.tokens.isEmpty else { throw FormulaSyntaxError.unexpectedEnd }
        let node = try parser.expression(minimumPrecedence: 1)
        if let extra = parser.peek { throw FormulaSyntaxError.unexpectedToken(describe(extra)) }
        return node
    }

    /// 函数名统一成大写，去掉 Excel 存新函数时加的前缀（`_xlfn.XLOOKUP`、`_xlfn._xlws.SORT`……）。
    static func canonicalFunctionName(_ name: String) -> String {
        var upper = name.uppercased()
        for prefix in ["_XLFN.", "_XLWS.", "_XLL."] {
            while upper.hasPrefix(prefix) { upper.removeFirst(prefix.count) }
        }
        return upper
    }

    private init(tokens: [FormulaToken]) {
        self.tokens = tokens
    }

    private var peek: FormulaToken.Kind? {
        position < tokens.count ? tokens[position].kind : nil
    }

    private mutating func expression(minimumPrecedence: Int) throws(FormulaSyntaxError) -> FormulaNode {
        var left = try unary()
        while case .op(let symbol)? = peek, let op = BinaryOperator(rawValue: symbol), op.precedence >= minimumPrecedence {
            position += 1
            let right = try expression(minimumPrecedence: op.precedence + 1)
            left = .binary(op, left, right)
        }
        return left
    }

    private mutating func unary() throws(FormulaSyntaxError) -> FormulaNode {
        switch peek {
        case .op("-")?:
            position += 1
            return .negate(try unary())
        case .op("+")?:
            position += 1
            return .unaryPlus(try unary())
        default:
            break
        }
        var node = try operand()
        while case .op("%")? = peek {
            position += 1
            node = .percent(node)
        }
        return node
    }

    /// 一个引用、函数或值，连同紧贴着它的 `@`（只取一格）、`:`（拼成区域）、`#`（铺到的整块）。
    /// `@`、`#` 是 Excel 界面上的写法，文件里写成 SINGLE(…)、ANCHORARRAY(…)，解析出来都是函数。
    /// `#` 只管紧挨着的那一个，`@` 管后面整个区域：两种写法互换时（FormulaForms）按同一条规矩找边界，不然存一次公式的意思就变了。
    private mutating func operand() throws(FormulaSyntaxError) -> FormulaNode {
        if case .op("@")? = peek {
            position += 1
            return .call("SINGLE", [try operand()])
        }
        var node = try spillable()
        while case .colon? = peek {
            position += 1
            node = .dynamicRange(node, try spillable())
        }
        return node
    }

    private mutating func spillable() throws(FormulaSyntaxError) -> FormulaNode {
        var node = try primary()
        // `A1:F1#` 切出来 `A1:F1` 是一个词，`#` 只管后面那个角：A1 到 F1 铺到的最后一格。
        if case .reference(let reference) = node, let last = reference.end, case .spill? = peek {
            position += 1
            let corner = ReferenceToken(sheet: reference.sheet, start: last, end: nil)
            node = .dynamicRange(.reference(ReferenceToken(sheet: reference.sheet, start: reference.start, end: nil)),
                                 .call("ANCHORARRAY", [.reference(corner)]))
        }
        while case .spill? = peek {
            position += 1
            node = .call("ANCHORARRAY", [node])
        }
        return node
    }

    /// 数组常量：同一行用逗号隔开，换行用分号，每行一样长。里面只能写常量。
    private mutating func arrayConstant() throws(FormulaSyntaxError) -> FormulaNode {
        var rows: [[CellValue]] = [[]]
        while true {
            var negative = false
            while case .op(let sign)? = peek, sign == "-" || sign == "+" {
                if sign == "-" { negative.toggle() }
                position += 1
            }
            guard let kind = peek else { throw FormulaSyntaxError.unexpectedEnd }
            position += 1
            switch kind {
            case .number(let value): rows[rows.count - 1].append(.number(negative ? -value : value))
            case .text(let value) where !negative: rows[rows.count - 1].append(.text(value))
            case .bool(let value) where !negative: rows[rows.count - 1].append(.bool(value))
            case .error(let value) where !negative: rows[rows.count - 1].append(.error(value))
            default: throw FormulaSyntaxError.unexpectedToken(Self.describe(kind))
            }
            guard let separator = peek else { throw FormulaSyntaxError.unexpectedEnd }
            position += 1
            switch separator {
            case .comma: continue
            case .semicolon: rows.append([])
            case .closeBrace:
                guard rows.allSatisfy({ $0.count == rows[0].count }) else { throw FormulaSyntaxError.unexpectedToken("}") }
                return .array(Grid(rows: rows.count, columns: rows[0].count, values: rows.flatMap { $0 }))
            default: throw FormulaSyntaxError.unexpectedToken(Self.describe(separator))
            }
        }
    }

    private mutating func primary() throws(FormulaSyntaxError) -> FormulaNode {
        guard let kind = peek else { throw FormulaSyntaxError.unexpectedEnd }
        position += 1
        switch kind {
        case .number(let value): return .number(value)
        case .text(let value): return .text(value)
        case .bool(let value): return .bool(value)
        case .error(let value): return .error(value)
        case .reference(let reference): return .reference(reference)
        case .structured(let reference): return .structured(reference)
        case .name(let name): return .name(name)
        case .function(let name): return .call(Self.canonicalFunctionName(name), try arguments())
        case .openParen:
            let inner = try expression(minimumPrecedence: 1)
            guard case .closeParen? = peek else { throw FormulaSyntaxError.unexpectedEnd }
            position += 1
            return inner
        case .openBrace: return try arrayConstant()
        default:
            throw FormulaSyntaxError.unexpectedToken(Self.describe(kind))
        }
    }

    /// 函数的参数，"(" 已经吃掉。空着的参数是 `.missing`；`f()` 没有参数。
    private mutating func arguments() throws(FormulaSyntaxError) -> [FormulaNode] {
        if case .closeParen? = peek {
            position += 1
            return []
        }
        var result: [FormulaNode] = []
        while true {
            switch peek {
            case .comma?, .closeParen?: result.append(.missing)
            default: result.append(try expression(minimumPrecedence: 1))
            }
            switch peek {
            case .comma?: position += 1
            case .closeParen?: position += 1; return result
            case let other?: throw FormulaSyntaxError.unexpectedToken(Self.describe(other))
            case nil: throw FormulaSyntaxError.unexpectedEnd
            }
        }
    }

    private static func describe(_ kind: FormulaToken.Kind) -> String {
        switch kind {
        case .op(let symbol): symbol
        case .name(let name), .function(let name): name
        case .comma: ","
        case .colon: ":"
        case .spill: "#"
        case .closeParen: ")"
        case .openParen: "("
        case .semicolon: ";"
        case .openBrace: "{"
        case .closeBrace: "}"
        case .reference: "cell reference"
        case .structured: "table reference"
        case .text: "text literal"
        case .number(let number): "\(number)"
        case .error(let error): error.code
        case .bool(let flag): flag ? "TRUE" : "FALSE"
        }
    }
}
