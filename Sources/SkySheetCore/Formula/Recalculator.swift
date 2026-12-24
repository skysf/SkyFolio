import Foundation
import Synchronization

public struct RecalcOptions: Sendable {
    /// TODAY() 用哪一天。nil 是本机时区的今天；自检里固定成某一天。
    public var today: CivilDate?
    /// 上一次重算排好的计划：公式没变就接着用（RecalcCache）。不给就每次从头排。
    public var cache: RecalcCache?

    public init(today: CivilDate? = nil, cache: RecalcCache? = nil) {
        self.today = today
        self.cache = cache
    }
}

/// 两次重算之间留着的计划（2026-11-14，设计 5.5 节）。
///
/// 改一格的值（最常见的编辑）时，公式一个没变，计算顺序也就不变；原来每次都把所有公式从头解析、找依赖、排顺序，
/// 一万行的还款表（5 万个公式）光这一步就占了重算的七成多。现在比一比工作簿里的公式（位置、原文、sheet 名），
/// 一样就直接用上一次的计划，只把值重新算一遍。结果和从头排一模一样：计划只由这几样定。
/// 一个窗口一份（SheetSession 带着），读文件时那一次重算也用它，打开后第一次编辑就不用再排。
public final class RecalcCache: Sendable {
    private typealias CachedSheets = [Int: (cells: SparseGrid<Cell>, formulas: FormulaLayout.SheetFormulas)]

    private struct Snapshot {
        let sheetIDs: [Int]
        let sheetNames: [String]
        let names: ReferenceBinder.Names
        let plan: RecalcPlan
        var sheets: CachedSheets
        /// 重算以后数组公式铺的大小变了：计划是按原来的大小排的，下一次要重排。
        var isStale = false
    }

    // 后台预检可和前台重算同时运行，计划和用于判断命中的格子必须一起读取。
    private let state = Mutex<Snapshot?>(nil)
    private let builds = Mutex(0)
    private let scans = Mutex(0)
    private let rescans = Mutex(0)

    public init() {}

    /// 一共从头排过几次计划（自检数它：只改值的编辑不该再排）。
    var planBuilds: Int { builds.withLock { $0 } }
    /// 一共整张表从头找过几次公式（自检数它：编辑以后只看改过的行）。
    var fullScans: Int { scans.withLock { $0 } }
    /// 一共重新看过几行（自检数它：改一格只看那一行）。
    var rowsRescanned: Int { rescans.withLock { $0 } }

    /// 算完、值写回去以后的格子记下来：下一次编辑只和它比。要是记的是写回之前的，公式多的表每个公式格子的值都变了，
    /// 下一次就成了每一行都「改过」（2026-11-14 实测，一万行的还款表改一格从约 95 毫秒退到 150）。写回只改值和状态，
    /// 公式本身没变，记下的接着用；只有 `reshaped` 这几个数组公式占的区域变了，换掉它们的记录，下一次重排计划。
    func noteCalculated(_ workbook: Workbook, from original: Workbook, reshaped: [FormulaLocation]) {
        state.withLock { snapshot in
            guard snapshot?.sheetIDs == original.sheets.map(\.id), snapshot?.sheetNames == original.sheets.map(\.name) else { return }
            for (index, (before, after)) in zip(original.sheets, workbook.sheets).enumerated() {
                guard let previous = snapshot?.sheets[before.id],
                      SparseGrid<Cell>.sameStorage(before.cells.rows, previous.cells.rows) else { continue }
                var formulas = previous.formulas
                for location in reshaped where location.sheet == index {
                    guard let formula = after.cells[location.address]?.formula else { continue }
                    formulas[location.address.row, default: [:]][location.address.column] = FormulaLayout.Entry(formula)
                }
                snapshot?.sheets[before.id] = (after.cells, formulas)
            }
            if !reshaped.isEmpty { snapshot?.isStale = true }
        }
    }

    /// 这个工作簿的计划。上一次见过的表只看改过的行：改过的行里公式（原文、数组范围）都没变、sheet 的顺序和名字也没变，
    /// 表格和定义的名称也没变，就是上一次的计划（计划只由这几样定），连整本的公式表都不用拼、不用比；否则拼出整本的公式
    /// （FormulaLayout）重排。
    func plan(for workbook: Workbook) -> RecalcPlan {
        plan(for: workbook, updatingCache: true)
    }

    /// 缓存未命中也只在本次检查里建计划，避免诊断挤掉打开工作簿的重算缓存。
    func inspectionPlan(for workbook: Workbook) -> RecalcPlan {
        plan(for: workbook, updatingCache: false)
    }

    private func plan(for workbook: Workbook, updatingCache: Bool) -> RecalcPlan {
        let previous = state.withLock { $0 }
        let known = previous?.sheets ?? [:]
        var next: CachedSheets = [:]
        var perSheet: [FormulaLayout.SheetFormulas] = []
        var fullScans = 0
        var rowsRescanned = 0
        var formulasChanged = known.count != workbook.sheets.count
        for sheet in workbook.sheets {
            var formulas: FormulaLayout.SheetFormulas
            if let previous = known[sheet.id] {
                formulas = previous.formulas
                // 不共用存储的行都重看一遍、按标量比公式原文（rowsNotShared、FormulaLayout.Entry）：只换了写法的公式
                // （é 和 e + U+0301）按 == 看不出来，计划就会接着用旧的。改一格时只有那一行不共用。
                let changed = sheet.cells.rowsNotShared(with: previous.cells)
                for row in changed {
                    let now = FormulaLayout.formulas(inRow: row, of: sheet.cells)
                    if now != formulas[row] {
                        formulas[row] = now
                        formulasChanged = true
                    }
                }
                rowsRescanned += changed.count
            } else {
                formulas = FormulaLayout.formulas(in: sheet.cells)
                formulasChanged = true
                fullScans += 1
            }
            if updatingCache { next[sheet.id] = (sheet.cells, formulas) }
            perSheet.append(formulas)
        }
        let ids = workbook.sheets.map(\.id)
        let sheetNames = workbook.sheets.map(\.name)
        let names = ReferenceBinder.Names(workbook)
        let plan: RecalcPlan
        let built: Bool
        if !formulasChanged, let previous, !previous.isStale, previous.sheetIDs == ids, previous.sheetNames == sheetNames, previous.names == names {
            plan = previous.plan
            built = false
        } else {
            plan = RecalcPlan(layout: FormulaLayout(workbook, sheets: perSheet), workbook: workbook,
                              parseCache: updatingCache ? .shared : FormulaParseCache())
            built = true
        }
        if updatingCache {
            state.withLock { $0 = Snapshot(sheetIDs: ids, sheetNames: sheetNames, names: names, plan: plan, sheets: next) }
            scans.withLock { $0 += fullScans }
            rescans.withLock { $0 += rowsRescanned }
            if built { builds.withLock { $0 += 1 } }
        }
        return plan
    }

    /// 整本的公式（自检拿它和从头找的对照）。
    func layout(for workbook: Workbook) -> FormulaLayout {
        let known = state.withLock { $0?.sheets ?? [:] }
        return FormulaLayout(workbook, sheets: workbook.sheets.map { known[$0.id]?.formulas ?? FormulaLayout.formulas(in: $0.cells) })
    }
}

public struct RecalcReport: Sendable {
    /// 算了几个公式。
    public var calculated = 0
    /// 算不了的公式和原因（显示的是文件里的缓存值）。
    public var notRecalculated: [FormulaLocation: String] = [:]
    public var circular: Set<FormulaLocation> = []
}

/// 整本重算（设计 5.5 节）。第一版每次都全算：几千行、几百个公式是毫秒级，慢了再做增量。
public enum Recalculator {
    /// 绝大多数工作簿算一遍就完。两种情况要再算：数组公式铺的大小变了，读到那一片的公式要排到它后面；
    /// INDIRECT、OFFSET 指到哪要算了才知道，读到的可能是上一遍的旧值，算到不变为止。遍数有上限，来回跳的不会没完没了。
    @discardableResult
    public static func recalculate(_ workbook: inout Workbook, options: RecalcOptions = RecalcOptions()) -> RecalcReport {
        for _ in 1..<10 {
            let (report, isSettled) = pass(&workbook, options: options)
            if isSettled { return report }
        }
        return pass(&workbook, options: options).report
    }

    private static func pass(_ workbook: inout Workbook, options: RecalcOptions) -> (report: RecalcReport, isSettled: Bool) {
        let plan = options.cache?.plan(for: workbook) ?? RecalcPlan(layout: FormulaLayout(workbook), workbook: workbook)
        let today = options.today ?? CivilDate.today()
        let state = RecalcState(workbook: workbook, todaySerial: DateSerial.serial(from: today, system: workbook.dateSystem),
                                plan: plan)
        if options.today == nil { state.dayFraction = CivilDate.dayFraction() }
        // INDIRECT、OFFSET 读到哪排不进先后：它们可能比铺格子的公式先算。那一片先留着上一遍的结果给它们读，轮到铺的时候再清；
        // 一上来就全清掉的话，它们每一遍读到的都是空格子，算多少遍也不对。
        state.clearSpills { plan.unsupported[$0] != nil || (plan.hasUnknownReferences && plan.arrays[$0] != nil && plan.parsed[$0] != nil) }
        var ranges: [FormulaLocation: CellRange] = [:]

        for location in plan.unsupported.keys {
            let formula = workbook.sheets[location.sheet].cells[location.address]?.formula
            state.values[location] = formula?.cachedValue ?? .error(.name)
        }
        for location in plan.circular {
            state.values[location] = .error(.circular)
        }
        for location in plan.order where !plan.circular.contains(location) {
            guard let node = plan.parsed[location] else { continue }
            let context = RecalcContext(state: state, currentSheet: location.sheet, currentCell: location.address)
            let array = plan.arrays[location]
            if array != nil { state.clearSpill(at: location) }
            let evaluator = Evaluator(context: context, arrays: array != nil)
            let value = evaluator.evaluate(node)
            var result = array == nil ? evaluator.scalar(value) : .empty
            if let array, state.deferred[location] == nil {
                do throws(CellError) {
                    let grid = try evaluator.grid(value)
                    if state.deferred[location] == nil { (result, ranges[location]) = state.spill(grid, at: location, as: array) }
                } catch {
                    (result, ranges[location]) = state.spill(Grid(single: .error(error)), at: location, as: array)
                }
            }
            if state.deferred[location] != nil {
                state.values[location] = workbook.sheets[location.sheet].cells[location.address]?.formula?.cachedValue ?? .error(.name)
                if array != nil { state.restoreSpill(at: location) }
            } else {
                // =A1 引用一个空格子显示 0，和 Excel 一样。
                state.values[location] = result == .empty ? .number(0) : result
            }
        }

        var report = RecalcReport()
        var reshaped: [FormulaLocation] = []
        var changed = state.spillsChanged
        // 铺出来的格子已经写在 state.workbook 里，公式的结果再写上去。
        workbook = state.workbook
        for (location, value) in state.values {
            guard var cell = workbook.sheets[location.sheet].cells[location.address], var formula = cell.formula else { continue }
            if let reason = state.deferred[location] {
                formula.status = .notRecalculated(reason)
                report.notRecalculated[location] = reason
            } else {
                formula.status = .calculated
                report.calculated += 1
            }
            if let range = ranges[location], formula.isDynamicArray, formula.arrayRange != range {
                formula.arrayRange = range
                reshaped.append(location)
            }
            changed = changed || cell.value != value
            cell.value = value
            cell.formula = formula
            workbook.sheets[location.sheet].cells[location.address] = cell
        }
        options.cache?.noteCalculated(workbook, from: state.original, reshaped: reshaped)
        report.circular = plan.circular
        return (report, reshaped.isEmpty && !(plan.hasUnknownReferences && changed))
    }
}

/// 一次重算里大家共用的东西：工作簿（只读）和已经算好的公式值。
final class RecalcState {
    /// 数组公式铺出来的格子边算边写在里面，后面的公式读得到。
    var workbook: Workbook
    /// 这一遍开始时的样子。
    let original: Workbook
    /// 铺出来的格子有没有哪一格和这一遍开始时不一样。
    var spillsChanged = false
    let todaySerial: Int
    var dayFraction: Decimal = 0
    let readsStoredResults: Bool
    var values: [FormulaLocation: CellValue] = [:]
    /// 计划已知和求值时发现的未重算公式。外面再套 IFERROR 也不能盖掉整个格子的原缓存。
    var deferred: [FormulaLocation: String]
    lazy var subtotalReferences = SubtotalReferences(workbook: workbook)
    /// 每张 sheet 用到的范围：一次重算里只算一次（查找函数裁整列引用时要用）。
    var usedRanges: [Int: CellRange?] = [:]

    init(workbook: Workbook, todaySerial: Int, plan: RecalcPlan? = nil) {
        self.workbook = workbook
        original = workbook
        self.todaySerial = todaySerial
        readsStoredResults = plan == nil
        deferred = plan?.unsupported.mapValues(\.english) ?? [:]
        if let plan { subtotalReferences = plan.subtotalReferences }
    }
}

/// 算某一个公式时的上下文。公式格子读算好的值，别的格子读字面值。
struct RecalcContext: EvaluationContext {
    let state: RecalcState
    let currentSheet: Int
    let currentCell: CellAddress

    var dateSystem: DateSystem { state.workbook.dateSystem }
    var todaySerial: Int { state.todaySerial }
    var dayFraction: Decimal { state.dayFraction }
    var sheetCount: Int { state.workbook.sheets.count }

    func sheetIndex(named name: String) -> Int? {
        state.workbook.sheetIndex(named: name)
    }

    func sheetName(_ index: Int) -> String? {
        state.workbook.sheets.indices.contains(index) ? state.workbook.sheets[index].name : nil
    }

    func hasFormula(sheet: Int, at address: CellAddress) -> Bool {
        state.workbook.sheets.indices.contains(sheet) && state.workbook.sheets[sheet].cells[address]?.formula != nil
    }

    /// 铺开了就是那一块；只有一格的数组公式是它自己。
    func arrayRange(sheet: Int, at address: CellAddress) -> CellRange? {
        guard state.workbook.sheets.indices.contains(sheet) else { return nil }
        let formula = state.workbook.sheets[sheet].cells[address]?.formula
        guard formula?.isDynamicArray == true || formula?.arrayRange != nil else { return nil }
        return state.workbook.sheets[sheet].spills[address] ?? CellRange(address)
    }

    func value(sheet: Int, at address: CellAddress) -> CellValue {
        let location = FormulaLocation(sheet: sheet, address: address)
        if let computed = state.values[location], state.deferred[location] == nil { return computed }
        guard state.workbook.sheets.indices.contains(sheet) else { return .error(.ref) }
        guard let cell = state.workbook.sheets[sheet].cells[address] else { return .empty }
        return read(cell, at: location)
    }

    func entries(in area: Area, filter: AreaEntryFilter) -> [(address: CellAddress, value: CellValue)] {
        guard state.workbook.sheets.indices.contains(area.sheet) else { return [] }
        let sheet = state.workbook.sheets[area.sheet]
        return sheet.cells.entries(in: area.range).compactMap { address, cell in
            let location = FormulaLocation(sheet: area.sheet, address: address)
            let hidden: Bool, nested: Bool
            switch filter {
            case .all: (hidden, nested) = (false, false)
            case .subtotal(let ignoreHiddenRows): (hidden, nested) = (ignoreHiddenRows, true)
            case .aggregate(let ignoreHiddenRows, let ignoreNested): (hidden, nested) = (ignoreHiddenRows, ignoreNested)
            }
            if case .all = filter {} else {
                // AGGREGATE 选了「不忽略」时，筛掉的行也算。
                if case .aggregate(false, _) = filter {} else if sheet.skipsInSubtotal(row: address.row, ignoringHidden: hidden) { return nil }
                if nested, cell.formula != nil, state.subtotalReferences.nested.contains(location) { return nil }
            }
            let value = read(cell, at: location)
            return value == .empty ? nil : (address, value)
        }
    }

    private func read(_ cell: Cell, at location: FormulaLocation) -> CellValue {
        guard let formula = cell.formula else { return cell.value }
        if state.deferred[location] != nil || (state.readsStoredResults && formula.status.wasNotRecalculated) {
            if let cache = formula.cachedValue, cache != .empty { return cache }
            let sheet = state.workbook.sheets[location.sheet].name
            markDeferred("Referenced formula in \(FormulaRewriter.quotedSheetName(sheet))!\(location.address.a1) could not be recalculated and has no cached value")
            return .error(.name)
        }
        return state.values[location] ?? cell.value
    }

    func validateSubtotal(in area: Area, ignoreHiddenRows: Bool) throws(CellError) {
        guard state.workbook.sheets.indices.contains(area.sheet) else { throw CellError.ref }
        let sheet = state.workbook.sheets[area.sheet]
        guard state.subtotalReferences.uncertain[area.sheet]?.contains(where: { address in
            area.range.contains(address) && !sheet.skipsInSubtotal(row: address.row, ignoringHidden: ignoreHiddenRows)
        }) == true else { return }
        markDeferred("SUBTOTAL cannot determine whether a referenced formula contains a nested subtotal")
        throw CellError.name
    }

    private func markDeferred(_ reason: String) {
        let location = FormulaLocation(sheet: currentSheet, address: currentCell)
        if state.deferred[location] == nil { state.deferred[location] = reason }
    }

    func usedRange(sheet: Int) -> CellRange? {
        guard state.workbook.sheets.indices.contains(sheet) else { return nil }
        if let cached = state.usedRanges[sheet] { return cached }
        let range = state.workbook.sheets[sheet].cells.usedRange
        state.usedRanges[sheet] = .some(range)
        return range
    }
}

private extension Sheet {
    /// 小计要不要跳过这一行：101–111 跳过所有藏着的，1–11 只跳过筛掉的。
    func skipsInSubtotal(row: Int, ignoringHidden: Bool) -> Bool {
        isHidden(.rows, row) && (ignoringHidden || filteredRows.contains { $0.contains(row) })
    }
}

private extension FormulaStatus {
    var wasNotRecalculated: Bool {
        if case .notRecalculated = self { return true }
        return false
    }
}
