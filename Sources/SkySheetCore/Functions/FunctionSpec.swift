import Foundation

/// 一个函数：名字、参数个数、怎么算。所有函数登记在一张表里（设计 5.2 节）。
struct FunctionSpec: Sendable {
    let name: String
    private let arguments: ClosedRange<Int>
    private let pairedAfter: Int?
    let canReturnReference: Bool
    let returnsArray: (@Sendable ([FormulaNode]) -> Bool)?
    let evaluate: @Sendable (FunctionArguments) throws(CellError) -> EvalValue

    init(_ name: String, _ arguments: ClosedRange<Int>,
         _ evaluate: @escaping @Sendable (FunctionArguments) throws(CellError) -> CellValue,
         pairedAfter: Int? = nil, returnsArray: (@Sendable ([FormulaNode]) -> Bool)? = nil) {
        self.name = name
        self.arguments = arguments
        self.pairedAfter = pairedAfter
        canReturnReference = false
        self.returnsArray = returnsArray
        self.evaluate = { arguments throws(CellError) in .value(try evaluate(arguments)) }
    }

    init(_ name: String, _ arguments: ClosedRange<Int>,
         returningReference evaluate: @escaping @Sendable (FunctionArguments) throws(CellError) -> EvalValue,
         pairedAfter: Int? = nil, returnsArray: (@Sendable ([FormulaNode]) -> Bool)? = nil) {
        self.name = name
        self.arguments = arguments
        self.pairedAfter = pairedAfter
        canReturnReference = true
        self.returnsArray = returnsArray
        self.evaluate = evaluate
    }

    /// 求值前也查这里，让成对参数的实现可以安全地每次取两个参数。
    func argumentCountIssue(_ count: Int) -> FormulaSupportReason? {
        if let issue = argumentCountRangeIssue(count) { return issue }
        if let pairedAfter, (count - pairedAfter) % 2 != 0 {
            return .unpairedArguments(function: name, leading: pairedAfter, count: count)
        }
        return nil
    }

    func argumentCountRangeIssue(_ count: Int) -> FormulaSupportReason? {
        return arguments.contains(count) ? nil : .argumentCount(name, arguments, count)
    }

    /// Excel 一个函数最多 255 个参数。
    static let many = 255
}

/// 第一版支持的函数（设计 5.3 节）。清单外的函数：公式原文和文件里的缓存值照样保留、照样显示，标「未重算」。
public enum FunctionLibrary {
    public struct Group: Sendable {
        public let title: LocalizedStringResource
        public var category: String { title.key }
        public let names: [String]
    }

    // 求值和对外目录共用这里的分类登记，以免能计算的函数漏在查询结果之外。
    private static let registrations: [(LocalizedStringResource, [FunctionSpec])] = [
        ("Conditional", ConditionalFunctions.all), ("Date", DateFunctions.all),
        ("Financial", FinancialFunctions.all), ("Information", InformationFunctions.all),
        ("Logical", LogicalFunctions.all), ("Lookup", LookupFunctions.all), ("Math", MathFunctions.all),
        ("Statistical", StatisticalFunctions.all), ("Text", TextFunctions.all),
    ]

    public static let groups: [Group] = registrations.map { category, specs in
        Group(title: category, names: specs.map(\.name).sorted())
    }

    static let specs = Dictionary(uniqueKeysWithValues: registrations.flatMap { _, specs in
        specs.map { ($0.name, $0) }
    })

    static func spec(named name: String) -> FunctionSpec? {
        specs[name]
    }

    /// 支持的函数名，按字母排。给 AI 看、给自检对账用。
    public static let names: [String] = specs.keys.sorted()
}
