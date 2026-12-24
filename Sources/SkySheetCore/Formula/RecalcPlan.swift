import Foundation
import Synchronization

/// 一个公式格子的位置：第几张 sheet、哪一格。
public struct FormulaLocation: Hashable, Comparable, Sendable {
    public var sheet: Int
    public var address: CellAddress

    public init(sheet: Int, address: CellAddress) {
        self.sheet = sheet
        self.address = address
    }

    public static func < (lhs: FormulaLocation, rhs: FormulaLocation) -> Bool {
        (lhs.sheet, lhs.address) < (rhs.sheet, rhs.address)
    }
}

/// 工作簿里的公式：每个公式格子的位置、原文、数组公式的范围，加上 sheet 名的顺序（公式按名字找 sheet）。
/// 重算的计划（RecalcPlan）只由它定：两次重算之间它没变（只改了值，这是最常见的编辑），上一次排好的计划整个接着用
/// （RecalcCache，2026-11-14）。收集时不按格子排序（顺序和计划无关）。
struct FormulaLayout: Equatable {
    struct Entry: Equatable {
        let source: String
        let arrayRange: CellRange?
        let isDynamicArray: Bool

        init(_ formula: CellFormula) {
            source = formula.source
            arrayRange = formula.arrayRange
            isDynamicArray = formula.isDynamicArray
        }

        /// 原文按标量比（ExactText）：规范等价、写法不同的两个公式切出来的词可能不一样，不能当成「没变」接着用旧计划。
        static func == (lhs: Entry, rhs: Entry) -> Bool {
            ExactText(lhs.source) == ExactText(rhs.source) && lhs.arrayRange == rhs.arrayRange
                && lhs.isDynamicArray == rhs.isDynamicArray
        }
    }

    /// 一张表里的公式，按行：行 → 列 → 公式。
    typealias SheetFormulas = [Int: [Int: Entry]]

    let sheetNames: [String]
    /// 表格和定义的名称：公式里按名字写的引用指到哪由它们定（ReferenceBinder）。
    let names: ReferenceBinder.Names
    let formulas: [FormulaLocation: Entry]

    init(_ workbook: Workbook) {
        self.init(workbook, sheets: workbook.sheets.map { Self.formulas(in: $0.cells) })
    }

    /// `sheets` 是每张表（按位置）里的公式（`formulas(in:)` 的结果，或者 RecalcCache 只改了几行的那一份）。
    init(_ workbook: Workbook, sheets: [SheetFormulas]) {
        sheetNames = workbook.sheets.map(\.name)
        names = ReferenceBinder.Names(workbook)
        var formulas: [FormulaLocation: Entry] = [:]
        for (sheetIndex, rows) in sheets.enumerated() {
            for (row, columns) in rows {
                for (column, entry) in columns {
                    formulas[FormulaLocation(sheet: sheetIndex, address: CellAddress(row: row, column: column))] = entry
                }
            }
        }
        self.formulas = formulas
    }

    /// 一张表里的公式（整张走一遍，不排序）。
    static func formulas(in cells: SparseGrid<Cell>) -> SheetFormulas {
        var rows: SheetFormulas = [:]
        cells.forEachUnordered { address, cell in
            guard let formula = cell.formula else { return }
            rows[address.row, default: [:]][address.column] = Entry(formula)
        }
        return rows
    }

    /// 一行里的公式；没有就是 nil。
    static func formulas(inRow row: Int, of cells: SparseGrid<Cell>) -> [Int: Entry]? {
        var columns: [Int: Entry] = [:]
        cells.forEach(inRowUnordered: row) { column, cell in
            guard let formula = cell.formula else { return }
            columns[column] = Entry(formula)
        }
        return columns.isEmpty ? nil : columns
    }
}

/// 解析过的公式（原文 → 语法树），跨重算留着：一万行的还款表每次重算都把 5 万个公式从头切词、解析一遍，
/// 占了重算的三成多（2026-11-14 实测）。解析只看原文，同一个原文结果一样。条目太多就整个清掉重来，内存有个上限。
/// 原文按标量做键（ExactText）：按 String 做键时，é 和 e + U+0301 两种写法共用一条，先读到读不出来的那个，后一个
/// 有效的公式也跟着「读不出来」、显示文件里的旧缓存值（反过来也一样；所有窗口共用这一份，会跨工作簿串）。
final class FormulaParseCache: Sendable {
    static let shared = FormulaParseCache()
    private static let limit = 500_000
    private let storage = Mutex<[ExactText: Result<FormulaNode, FormulaSyntaxError>]>([:])

    var entryCount: Int { storage.withLock { $0.count } }

    func parse(_ source: String) -> Result<FormulaNode, FormulaSyntaxError> {
        let key = ExactText(source)
        if let hit = storage.withLock({ $0[key] }) { return hit }
        let result = Result { () throws(FormulaSyntaxError) -> FormulaNode in try FormulaParser.parse(source) }
        storage.withLock { cache in
            if cache.count >= Self.limit { cache.removeAll(keepingCapacity: true) }
            cache[key] = result
        }
        return result
    }
}

/// 依赖收集和求值用同一份识别结果，避免每碰到一个小计区域就重新分析一遍公式。
struct SubtotalReferences {
    private(set) var nested: Set<FormulaLocation> = []
    private(set) var uncertain: [Int: [CellAddress]] = [:]

    init() {}

    /// 单条公式求值没有重算计划，只有遇到小计时才建这份索引。
    init(workbook: Workbook) {
        for (sheet, model) in workbook.sheets.enumerated() {
            model.cells.forEachUnordered { address, cell in
                guard let source = cell.formula?.source else { return }
                record(FormulaLocation(sheet: sheet, address: address), source: source,
                       parsed: FormulaParseCache.shared.parse(source))
            }
        }
    }

    mutating func record(_ location: FormulaLocation, source: String, parsed: Result<FormulaNode, FormulaSyntaxError>) {
        // 小计不算别的小计，AGGREGATE 也是一种。
        let presence: FormulaCallPresence = switch parsed {
        case .success(let node): node.containsCall("SUBTOTAL") || node.containsCall("AGGREGATE") ? .present : .absent
        case .failure: FormulaLexer.callPresence("SUBTOTAL", in: source)
        }
        switch presence {
        case .present: nested.insert(location)
        case .unknown: uncertain[location.sheet, default: []].append(location.address)
        case .absent: break
        }
    }
}

/// 一次重算的准备（设计 5.5 节）：解析每个公式、挑出算不了的、找出公式之间的依赖、排好先后。
///
/// 排序不用递归：几百行的还款计划表每一行都引用上一行，递归深度就是行数，会把后台线程的栈撑爆。
/// 所以先用显式的栈排出顺序，再按顺序一个个算，每个格子算的时候它引用的公式都已经算好了。
struct RecalcPlan {
    /// 计划会被每次改值后的重算复用，英文状态文字只在排计划时生成一次。
    struct Unsupported {
        let reason: FormulaSupportReason
        let english: String

        init(_ reason: FormulaSupportReason) {
            self.reason = reason
            english = reason.english
        }
    }

    /// 数组公式的结果往哪铺：写死的一块，还是多大铺多大。
    enum ArrayKind: Equatable {
        case fixed(CellRange)
        case dynamic
    }

    private(set) var arrays: [FormulaLocation: ArrayKind] = [:]
    /// 有 INDIRECT、OFFSET 这类指到哪要算了才知道的引用：依赖收集不全，要多算一遍直到不变（Recalculator）。
    private(set) var hasUnknownReferences = false
    private(set) var parsed: [FormulaLocation: FormulaNode] = [:]
    /// 算不了的公式和原因。它们显示文件里的缓存值（设计 5.3 节）。
    private(set) var unsupported: [FormulaLocation: Unsupported] = [:]
    private(set) var order: [FormulaLocation] = []
    private(set) var circular: Set<FormulaLocation> = []
    private(set) var subtotalReferences = SubtotalReferences()

    init(workbook: Workbook, parseCache: FormulaParseCache = .shared) {
        self.init(layout: FormulaLayout(workbook), workbook: workbook, parseCache: parseCache)
    }

    /// `layout` 是 `workbook` 里的公式（FormulaLayout）。计划只由公式的位置、原文和 sheet 名定，和别的格子的值无关。
    init(layout: FormulaLayout, workbook: Workbook, parseCache: FormulaParseCache = .shared) {
        // 每张 sheet 上哪些格子有公式：sheet → 列 → 行（从小到大）。找依赖时按列二分查找。
        var formulaCells: [Int: [Int: [Int]]] = [:]
        let binder = ReferenceBinder(workbook)
        // 多于一格的数组公式：谁读到了它铺的地方，谁就要排在它后面。按上一次铺到的算，这次变了就再排一次（Recalculator）。
        var spilled: [Int: [(range: CellRange, anchor: FormulaLocation)]] = [:]
        for (location, formula) in layout.formulas {
            formulaCells[location.sheet, default: [:]][location.address.column, default: []].append(location.address.row)
            let result = parseCache.parse(formula.source)
            subtotalReferences.record(location, source: formula.source, parsed: result)
            if formula.isDynamicArray {
                arrays[location] = .dynamic
            } else if let range = formula.arrayRange {
                arrays[location] = .fixed(range)
            }
            if let range = formula.arrayRange, range.start != range.end { spilled[location.sheet, default: []].append((range, location)) }
            switch result {
            case .failure(let error):
                unsupported[location] = Unsupported(.syntax(error))
            case .success(let written):
                do throws(FormulaSupportReason) {
                    let node = try binder.bind(written, at: location)
                    if let reason = Self.unsupportedReason(node, workbook: workbook) { throw reason }
                    parsed[location] = node
                    hasUnknownReferences = hasUnknownReferences || Self.hasUnknownReferences(node)
                } catch {
                    unsupported[location] = Unsupported(error)
                }
            }
        }
        // 每张 sheet 有公式的列，从左到右：找依赖时按这个顺序，排出来的计算顺序每次都一样（以前按字典的顺序走，每次启动
        // 可能不同；算出来的值和顺序无关，标哪些格子「循环引用」也和顺序无关，见 topologicalOrder）。
        var formulaColumns: [Int: [(column: Int, rows: [Int])]] = [:]
        for (sheet, columns) in formulaCells {
            formulaColumns[sheet] = columns.keys.sorted().map { (column: $0, rows: columns[$0]!.sorted()) }
        }

        for (location, range) in conflictingArrays(formulaColumns) {
            parsed[location] = nil
            unsupported[location] = Unsupported(.arrayRangeConflict(range))
        }

        var dependencies: [FormulaLocation: [FormulaLocation]] = [:]
        var definiteDependencies: [FormulaLocation: [FormulaLocation]] = [:]
        for (location, node) in parsed {
            var found: [FormulaLocation] = []
            var possible: [FormulaLocation] = []
            Self.forEachReference(in: node) { name, range, use in
                guard let sheet = name.map({ workbook.sheetIndex(named: $0) }) ?? location.sheet else { return }
                for (covered, anchor) in spilled[sheet] ?? [] where covered.intersection(range) != nil && !range.contains(anchor.address) {
                    if use == .possibleTarget { possible.append(anchor) } else { found.append(anchor) }
                }
                guard let columns = formulaColumns[sheet] else { return }
                for (column, rows) in columns where (range.start.column...range.end.column).contains(column) {
                    var index = rows.lowerBound(of: range.start.row)
                    while index < rows.count, rows[index] <= range.end.row {
                        let dependency = FormulaLocation(sheet: sheet, address: CellAddress(row: rows[index], column: column))
                        index += 1
                        // 小计不读别的小计。自己引用自己仍是循环；行隐藏状态随编辑变化，留到求值时判断。
                        if use == .subtotal, dependency != location, subtotalReferences.nested.contains(dependency) { continue }
                        if use == .possibleTarget { possible.append(dependency) } else { found.append(dependency) }
                    }
                }
            }
            if possible.isEmpty {
                dependencies[location] = found
            } else {
                definiteDependencies[location] = found
                dependencies[location] = found + possible
            }
        }
        let (evaluationOrder, possibleCycles) = Self.topologicalOrder(parsed.keys.sorted(), dependencies)
        order = evaluationOrder
        circular = possibleCycles
        if definiteDependencies.keys.contains(where: possibleCycles.contains) {
            // 全图决定计算顺序。只用确定的边复查成环的格子，仍成环才写循环错误。
            var confirmedEdges: [FormulaLocation: [FormulaLocation]] = [:]
            for location in possibleCycles {
                let edges = definiteDependencies[location] ?? dependencies[location] ?? []
                confirmedEdges[location] = edges.filter(possibleCycles.contains)
            }
            (_, circular) = Self.topologicalOrder(possibleCycles.sorted(), confirmedEdges)
            for location in possibleCycles.subtracting(circular) {
                parsed[location] = nil
                unsupported[location] = Unsupported(.possibleIndexCycle)
            }
        }
    }

    /// 写死区域的数组公式里，铺不得的那些：区域大得离谱，不从自己这一格开始，里面还有别的公式，或者和另一个数组叠在一起。
    /// 规范的文件不会这样；真遇到了，铺下去会盖掉别的公式，整张表那么大的还会把内存撑爆。它们照旧显示文件里的结果。
    private func conflictingArrays(_ formulaColumns: [Int: [(column: Int, rows: [Int])]]) -> [(FormulaLocation, CellRange)] {
        var fixed: [Int: [(anchor: FormulaLocation, range: CellRange)]] = [:]
        for (location, kind) in arrays {
            if case .fixed(let range) = kind { fixed[location.sheet, default: []].append((location, range)) }
        }
        var result: [(FormulaLocation, CellRange)] = []
        for (sheet, members) in fixed {
            var sorted = members.sorted { $0.range.start.row < $1.range.start.row }
            sorted.removeAll { anchor, range in
                let hasOther = (formulaColumns[sheet] ?? []).contains { column, rows in
                    guard (range.start.column...range.end.column).contains(column) else { return false }
                    var index = rows.lowerBound(of: range.start.row)
                    if column == anchor.address.column, index < rows.count, rows[index] == anchor.address.row { index += 1 }
                    return index < rows.count && rows[index] <= range.end.row
                }
                let isBad = range.start != anchor.address || range.columnCount > Grid.limit / range.rowCount || hasOther
                if isBad { result.append((anchor, range)) }
                return isBad
            }
            // 从上往下扫：还没扫完的那些里，列也重叠的就是叠上了。
            var open: [(anchor: FormulaLocation, range: CellRange)] = []
            for member in sorted {
                open.removeAll { $0.range.end.row < member.range.start.row }
                if open.contains(where: { $0.range.intersection(member.range) != nil }) { result.append((member.anchor, member.range)) }
                else { open.append(member) }
            }
        }
        return result
    }

    /// 为什么算不了；能算返回 nil。
    static func unsupportedReason(_ node: FormulaNode, workbook: Workbook) -> FormulaSupportReason? {
        switch node {
        case .call(let name, let arguments):
            guard let spec = FunctionLibrary.spec(named: name) else { return .function(name) }
            // 成对参数和数组返回由兼容性检查报告。这里保留这些调用，让外层函数处理它们求出的值或错误。
            if let reason = spec.argumentCountRangeIssue(arguments.count) { return reason }
            if let reason = arguments.lazy.compactMap({ unsupportedReason($0, workbook: workbook) }).first { return reason }
            if case .unknown = expandedTarget(of: name, arguments: arguments) { return .unknownConditionalTarget(function: name) }
            return nil
        case .name(let name):
            return .definedName(name)
        case .structured(let reference):
            return .unknownTable(reference.table ?? "")
        case .dynamicRange(let first, let last):
            return unsupportedReason(first, workbook: workbook) ?? unsupportedReason(last, workbook: workbook)
        case .binding(_, let values, let body):
            return values.lazy.compactMap { unsupportedReason($0, workbook: workbook) }.first ?? unsupportedReason(body, workbook: workbook)
        case .reference(let reference):
            if let sheet = reference.sheet, workbook.sheetIndex(named: sheet) == nil {
                return .missingSheet(sheet)
            }
            return nil
        case .negate(let operand), .unaryPlus(let operand), .percent(let operand):
            return unsupportedReason(operand, workbook: workbook)
        case .binary(_, let left, let right):
            return unsupportedReason(left, workbook: workbook) ?? unsupportedReason(right, workbook: workbook)
        case .number, .text, .bool, .error, .array, .missing, .variable:
            return nil
        }
    }

    private static func hasUnknownReferences(_ node: FormulaNode) -> Bool {
        switch node {
        case .call(let name, let arguments): name == "OFFSET" || name == "INDIRECT" || arguments.contains(where: hasUnknownReferences)
        case .negate(let operand), .unaryPlus(let operand), .percent(let operand): hasUnknownReferences(operand)
        case .binary(_, let left, let right), .dynamicRange(let left, let right): hasUnknownReferences(left) || hasUnknownReferences(right)
        case .binding(_, let values, let body): hasUnknownReferences(body) || values.contains(where: hasUnknownReferences)
        case .number, .text, .bool, .error, .array, .reference, .structured, .missing, .name, .variable: false
        }
    }

    private enum ReferenceUse {
        case ordinary, subtotal, expandedTarget, possibleTarget
    }

    private static func forEachReference(in node: FormulaNode, use: ReferenceUse = .ordinary,
                                         _ body: (String?, CellRange, ReferenceUse) -> Void) {
        switch node {
        case .reference(let reference):
            if use != .expandedTarget { body(reference.sheet, reference.range, use) }
        case .unaryPlus(let operand): forEachReference(in: operand, use: use, body)
        case .negate(let operand), .percent(let operand): forEachReference(in: operand, body)
        case .binary(_, let left, let right):
            forEachReference(in: left, body)
            forEachReference(in: right, body)
        case .dynamicRange(let first, let last):
            // 两头各自可能落在哪都知道：整块围起来都算读到了。不知道的（OFFSET）靠多算一遍。
            if case .reference(let sheet, let start, _) = referenceBounds(of: first),
               case .reference(let other, let end, _) = referenceBounds(of: last), sheet == other || other == nil {
                body(sheet, start.union(end), use)
            }
            forEachReference(in: first, use: .expandedTarget, body)
            forEachReference(in: last, use: .expandedTarget, body)
        case .binding(_, let values, let calculation):
            for value in values { forEachReference(in: value, body) }
            forEachReference(in: calculation, body)
        case .call(let name, let arguments):
            let target = expandedTarget(of: name, arguments: arguments)
            let parameters = FunctionLibrary.spec(named: name)?.parameters ?? .values
            for (index, argument) in arguments.enumerated() {
                if parameters[index] == .position, case .reference = argument { continue }
                if index == 2, case .range(let sheet, let range, let possible) = target {
                    body(sheet, range, possible ? .possibleTarget : .ordinary)
                    // 展开的范围已经覆盖目标；INDEX 的行列参数还需要单独收集依赖。
                    forEachReference(in: argument, use: .expandedTarget, body)
                } else if name == "SUBTOTAL" && index > 0 || name == "AGGREGATE" && index > 1 && ignoresNestedSubtotals(arguments) {
                    forEachReference(in: argument, use: .subtotal, body)
                } else {
                    forEachReference(in: argument, use: name == "INDEX" && index == 0 ? use : .ordinary, body)
                }
            }
        case .number, .text, .bool, .error, .array, .missing, .name, .structured, .variable: break
        }
    }

    /// AGGREGATE 的选项 0–3 不算嵌套的小计，4–7 照算。选项写在别的格子里的，要算了才知道：当成照算，宁可多排一层先后。
    private static func ignoresNestedSubtotals(_ arguments: [FormulaNode]) -> Bool {
        guard arguments.count > 1, let option = literalInteger(arguments[1]) else { return false }
        return option < 4
    }

    private enum ReferenceSelection {
        /// `possible`：INDEX 的行列要算了才知道，落在那一块里的哪里都行；最大是几行几列（行列给 0 就是整行整列）。
        case wholeRange, fixedCell, possible(rows: Int, columns: Int)

        var isPossible: Bool { if case .possible = self { true } else { false } }
    }

    private enum ReferenceBounds {
        case scalar, unknown
        case reference(sheet: String?, bounds: CellRange, selection: ReferenceSelection)

        var size: (rows: Int, columns: Int)? {
            switch self {
            case .scalar, .reference(_, _, .fixedCell): (1, 1)
            case .reference(_, _, .possible(let rows, let columns)): (rows, columns)
            case .reference(_, let bounds, .wholeRange): (bounds.rowCount, bounds.columnCount)
            case .unknown: nil
            }
        }
    }

    private static func referenceBounds(of node: FormulaNode) -> ReferenceBounds {
        switch node {
        case .reference(let reference): return .reference(sheet: reference.sheet, bounds: reference.range, selection: .wholeRange)
        case .unaryPlus(let operand): return referenceBounds(of: operand)
        case .call("INDEX", let arguments):
            guard let source = arguments.first else { return .scalar }
            let bounds = referenceBounds(of: source)
            guard case .reference(let sheet, let area, let selection) = bounds else { return bounds }
            let (range, picked) = picked(arguments, from: area, isKnown: !selection.isPossible)
            return .reference(sheet: sheet, bounds: range, selection: picked)
        case .call(let name, _): return FunctionLibrary.spec(named: name)?.canReturnReference == false ? .scalar : .unknown
        case .name, .structured, .dynamicRange, .variable, .binding: return .unknown
        default: return .scalar
        }
    }

    /// INDEX(区域, 行, [列]) 取出来的那一块。行列写死的，和求值用同一条规矩（LookupFunctions.indexed）；要算了才知道的，
    /// 给最大可能的大小：SUMIF 按条件区域的大小展开求和区域，估小了就漏掉依赖，算出来是上一遍的旧值。
    private static func picked(_ arguments: [FormulaNode], from area: CellRange, isKnown: Bool)
        -> (bounds: CellRange, selection: ReferenceSelection) {
        let row = arguments.count > 1 ? literalInteger(arguments[1]) : 0
        let column = arguments.count > 2 ? literalInteger(arguments[2]) : nil
        let hasColumn = arguments.count > 2
        if isKnown, let row, column != nil || !hasColumn, let range = try? LookupFunctions.indexed(area, row: row, column: column) {
            return (range, range.start == range.end ? .fixedCell : .wholeRange)
        }
        // 只有一行的区域，INDEX(区域, n) 的 n 是列号；多行多列只给行号，取的是一整行。
        let isRowOfCells = area.rowCount == 1 && !hasColumn
        let oneRow = row.map { $0 != 0 } == true && !isRowOfCells
        let oneColumn = hasColumn ? column.map { $0 != 0 } == true : isRowOfCells && row.map { $0 != 0 } == true
        return (area, .possible(rows: oneRow ? 1 : area.rowCount, columns: oneColumn ? 1 : area.columnCount))
    }

    private static func literalInteger(_ node: FormulaNode) -> Int? {
        let value: CellValue
        switch node {
        case .number(let number): value = .number(number)
        case .text(let text): value = .text(text)
        case .bool(let flag): value = .bool(flag)
        case .missing: value = .empty
        case .unaryPlus(let operand): return literalInteger(operand)
        default: return nil
        }
        guard let number = try? Coercion.number(value) else { return nil }
        return DecimalMath.int(number)
    }

    private enum ConditionalTarget {
        case none, unknown
        case range(sheet: String?, range: CellRange, possible: Bool)
    }

    private static func expandedTarget(of name: String, arguments: [FormulaNode]) -> ConditionalTarget {
        guard (name == "SUMIF" || name == "AVERAGEIF"), arguments.count == 3 else { return .none }
        let target = referenceBounds(of: arguments[2])
        switch target {
        case .scalar: return .none
        case .unknown: return .unknown
        case .reference(let sheet, let bounds, let selection):
            guard let size = referenceBounds(of: arguments[0]).size else { return .unknown }
            // 动态 INDEX 的起点可随值变化，覆盖整个包围盒，编辑值时仍能复用计划。
            let possible = selection.isPossible
            let starts = possible ? bounds : CellRange(bounds.start)
            let expanded = starts.extendingEnd(byRows: size.rows - 1, byColumns: size.columns - 1)
            return .range(sheet: sheet, range: expanded, possible: possible)
        }
    }

    /// 计算顺序和循环引用：按强连通分量来（Tarjan，显式的栈，一万层深的链也不爆栈）。
    ///
    /// 在给定的图上，一个分量里的公式两两能互相走到：有两个以上、或者只有一个但引用了自己，就是一个环，里面**每一个**都标
    /// 「循环引用」（设计 5.5 节）。分量只由依赖关系定，和从哪开始走、先走哪个引用无关，所以标哪些格子每次都一样。
    /// 原来深度优先碰到「还在栈上的格子」才把栈上那一段标上，同一个环里从别的路走到、当时已经走完的公式会漏标：
    /// A1 = SUM(B1:C1)、B1 = A1、C1 = IFERROR(B1,7)，先走 B1 就漏了 C1，C1 显示 7（2026-11-15，Codex 审 PR #10 时指出，
    /// 自检 circularChecks 复现）。
    ///
    /// Tarjan 给出分量的先后是「被引用的先出来」，一个接一个排起来就是计算顺序：不在环上的公式，它引用的公式都排在它
    /// 前面；在环上的事先都填成错误值，先后无所谓。
    private static func topologicalOrder(_ roots: [FormulaLocation],
                                         _ dependencies: [FormulaLocation: [FormulaLocation]])
        -> ([FormulaLocation], Set<FormulaLocation>) {
        // 位置换成连续的编号（roots 在最前面，按原来的顺序），后面全用数组。
        var ids: [FormulaLocation: Int] = [:]
        var nodes: [FormulaLocation] = []
        ids.reserveCapacity(roots.count)
        nodes.reserveCapacity(roots.count)
        func id(of location: FormulaLocation) -> Int {
            if let known = ids[location] { return known }
            ids[location] = nodes.count
            nodes.append(location)
            return nodes.count - 1
        }
        for root in roots { _ = id(of: root) }
        var edges: [[Int]] = []
        edges.reserveCapacity(nodes.count)
        var next = 0
        while next < nodes.count {   // 引用到的公式（算不了的那些）也编上号，接着往后排
            edges.append((dependencies[nodes[next]] ?? []).map { id(of: $0) })
            next += 1
        }

        var index = [Int](repeating: -1, count: nodes.count)
        var lowlink = [Int](repeating: 0, count: nodes.count)
        var onStack = [Bool](repeating: false, count: nodes.count)
        var component: [Int] = []
        var counter = 0
        var order: [FormulaLocation] = []
        order.reserveCapacity(nodes.count)
        var circular: Set<FormulaLocation> = []
        var calls: [(node: Int, edge: Int)] = []
        func enter(_ node: Int) {
            index[node] = counter
            lowlink[node] = counter
            counter += 1
            component.append(node)
            onStack[node] = true
            calls.append((node, 0))
        }
        for root in roots.indices where index[root] < 0 {
            enter(root)
            while let (node, edge) = calls.last {
                if edge < edges[node].count {
                    calls[calls.count - 1].edge += 1
                    let child = edges[node][edge]
                    if index[child] < 0 {
                        enter(child)
                    } else if onStack[child] {
                        lowlink[node] = min(lowlink[node], index[child])
                    }
                    continue
                }
                calls.removeLast()
                if let parent = calls.last?.node { lowlink[parent] = min(lowlink[parent], lowlink[node]) }
                guard lowlink[node] == index[node] else { continue }
                // node 是一个分量的根：栈上它以上的都是这个分量。
                let start = component.lastIndex(of: node)!
                let members = component[start...]
                let isCycle = members.count > 1 || edges[node].contains(node)
                for member in members {
                    onStack[member] = false
                    order.append(nodes[member])
                    if isCycle { circular.insert(nodes[member]) }
                }
                component.removeSubrange(start...)
            }
        }
        return (order, circular)
    }
}

extension [Int] {
    /// 第一个 ≥ value 的位置（数组从小到大排好）。
    func lowerBound(of value: Int) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if self[middle] < value { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
