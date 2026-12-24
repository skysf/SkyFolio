import Foundation

/// 函数的一个参数要什么。数组来了怎么办全看它（Evaluator.lifted）。
enum ParameterKind: Sendable {
    /// 一个值。给了数组就逐个算，结果也是数组：`LEN({"a","bb"})` 是 {1,2}。
    case value
    /// 条件选中才用的值（IF 的两个分支）。本身是数组不触发逐个算；别的参数触发了，就跟着取对应的那个。
    case branch
    /// 一块区域或一串数，整个拿走。
    case range
    /// 和 `range` 一样整个拿走，而且里面的式子总按数组算，不用写成数组公式：`SUMPRODUCT((A1:A9="x")*B1:B9)`。
    case array
    /// 只看引用的位置和大小，不读里面的值：ROW(A5)、ROWS(A1:A9)、OFFSET 的起点。不算依赖，写在 A5 里也不是循环引用。
    case position
}

/// 每个参数要什么：开头几个一一写明，后面的按 `repeating` 循环。
struct ParameterKinds: Sendable {
    let leading: [ParameterKind]
    let repeating: [ParameterKind]

    init(_ leading: ParameterKind..., repeating: [ParameterKind] = [.value]) {
        self.leading = leading
        self.repeating = repeating
    }

    static let values = ParameterKinds()
    static let ranges = ParameterKinds(repeating: [.range])
    static let arrays = ParameterKinds(repeating: [.array])

    subscript(index: Int) -> ParameterKind {
        index < leading.count ? leading[index] : repeating[(index - leading.count) % repeating.count]
    }
}

/// 一个函数：名字、参数个数、怎么算。所有函数登记在一张表里（设计 5.2 节）。
struct FunctionSpec: Sendable {
    /// 结果的形状，不求值就能知道的那部分（FormulaArrays 用它决定输入的公式要不要当数组公式）。
    enum Result: Sendable {
        /// 总是一个值。
        case single
        /// 可能是一块值：FILTER、SORT、SEQUENCE。
        case array
        /// 可能是一块区域：INDEX(…, 0)、OFFSET。
        case area
        /// 返回的区域有几列（几行）就是几格：XLOOKUP。
        case lookup
        /// 选中哪个分支就是哪个：IF、CHOOSE。
        case branch
        /// 给一块区域才是一块值：ROW(A1:A3) 是 {1;2;3}。
        case arrayOfRange
    }

    let name: String
    private let arguments: ClosedRange<Int>
    private let pairedAfter: Int?
    let parameters: ParameterKinds
    let result: Result
    /// 能当引用用（SUMIF 的求和区域这类地方要引用本身），依赖收集时要按「不知道指哪」处理。
    let canReturnReference: Bool
    let evaluate: @Sendable (FunctionArguments) throws(CellError) -> EvalValue

    init(_ name: String, _ arguments: ClosedRange<Int>, takes parameters: ParameterKinds = .values,
         _ evaluate: @escaping @Sendable (FunctionArguments) throws(CellError) -> CellValue, pairedAfter: Int? = nil) {
        self.init(name, arguments, takes: parameters, returns: .single,
                  { arguments throws(CellError) in .value(try evaluate(arguments)) }, pairedAfter: pairedAfter)
    }

    init(_ name: String, _ arguments: ClosedRange<Int>, takes parameters: ParameterKinds = .values, returns result: Result,
         _ evaluate: @escaping @Sendable (FunctionArguments) throws(CellError) -> EvalValue, pairedAfter: Int? = nil) {
        self.name = name
        self.arguments = arguments
        self.pairedAfter = pairedAfter
        self.parameters = parameters
        self.result = result
        canReturnReference = if case .area = result { true } else { false }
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

/// 支持的函数（设计 5.3 节）。清单外的函数：公式原文和文件里的缓存值照样保留、照样显示，标「未重算」。
public enum FunctionLibrary {
    public struct Group: Sendable {
        public let title: LocalizedStringResource
        public var category: String { title.key }
        public let names: [String]
    }

    // 求值和对外目录共用这里的分类登记，以免能计算的函数漏在查询结果之外。
    private static let registrations: [(LocalizedStringResource, [FunctionSpec])] = [
        ("Array", ArrayFunctions.all), ("Conditional", ConditionalFunctions.all), ("Date", DateFunctions.all + CalendarFunctions.all),
        ("Financial", FinancialFunctions.all), ("Information", InformationFunctions.all),
        ("Logical", LogicalFunctions.all), ("Lookup", LookupFunctions.all), ("Math", MathFunctions.all + NumericFunctions.all),
        ("Statistical", StatisticalFunctions.all + DescriptiveFunctions.all + [AggregateFunction.spec]), ("Text", TextFunctions.all + StringFunctions.all),
    ]

    public static let groups: [Group] = registrations.map { category, specs in
        Group(title: category, names: specs.map(\.name).sorted())
    }

    static let specs = Dictionary(uniqueKeysWithValues: (registrations.flatMap { _, specs in specs } + operators).map { ($0.name, $0) })

    /// 界面上写成 `#`、`@` 的两个运算，文件里是函数。不进对外的目录。
    static let operators = ArrayFunctions.operators

    /// 从「分析工具库」来的函数，参数比别的严：逻辑值是 #VALUE!，空着的是 #N/A。
    static let toolPak: Set<String> = ["EDATE", "EOMONTH", "NETWORKDAYS", "WORKDAY", "YEARFRAC", "WEEKNUM", "MROUND", "QUOTIENT",
                                       "GCD", "LCM", "RANDBETWEEN", "EFFECT", "NOMINAL", "CUMPRINC", "CUMIPMT"]

    static func spec(named name: String) -> FunctionSpec? {
        specs[name]
    }

    /// 支持的函数名，按字母排。给 AI 看、给自检对账用。
    public static let names: [String] = groups.flatMap(\.names).sorted()
}
