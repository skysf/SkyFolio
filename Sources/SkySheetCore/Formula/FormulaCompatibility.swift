import Foundation

public struct FormulaIssue: Sendable {
    public let sheetID: Int
    public let sheetName: String
    public let sheetVisibility: SheetVisibility
    public let address: CellAddress
    /// 保留模型原文（不加等号）。跟随者没有可展开的原文时留空，不能拿主格的引用冒充。
    public let source: String
    public let reasons: [FormulaSupportReason]

    let arrayRange: CellRange?
    let storedRecord: StoredFormula?

    /// 面板的结果是快照。定位前逐字核对公式及其结构，避免跳到已经替换的公式。
    public func matchesFormula(in sheet: Sheet) -> Bool {
        guard sheet.id == sheetID, let formula = sheet.cells[address]?.formula else { return false }
        return ExactText(formula.source) == ExactText(source) && formula.arrayRange == arrayRange
            && sheet.storedFormulas[address] == storedRecord
    }
}

extension Workbook {
    /// 只读重算计划，连 pending 的公式也能查。按表查询仍考虑跨表引用形成的环；不对缓存值求值。
    /// 扫描任务取消时可提前退出，调用方应丢弃取消任务的结果。
    public func formulaIssues(sheet index: Int? = nil, cache: RecalcCache? = nil) -> [FormulaIssue] {
        guard !Task.isCancelled else { return [] }
        let plan = cache?.inspectionPlan(for: self) ?? RecalcPlan(workbook: self, parseCache: FormulaParseCache())
        var reasons: [FormulaLocation: [FormulaSupportReason]] = [:]
        for (location, unsupported) in plan.unsupported where index == nil || location.sheet == index {
            reasons[location] = [unsupported.reason]
        }
        for location in plan.circular where index == nil || location.sheet == index {
            reasons[location] = [.circular]
        }
        for (location, node) in plan.parsed where index == nil || location.sheet == index {
            guard !Task.isCancelled else { return [] }
            if let reason = Self.staticCallIssue(node) { reasons[location, default: []].append(reason) }
        }
        for (i, sheet) in sheets.enumerated() where index == nil || index == i {
            guard !Task.isCancelled else { return [] }
            // 空的 <f> 可能是模拟运算表，也可能是没有主格的跟随者；只有仍与本格相符的记录才解释得了它。
            for (address, record) in sheet.storedFormulas where record.describes(sheet.cells[address]) {
                let location = FormulaLocation(sheet: i, address: address)
                if let range = record.dataTableRange(at: address) {
                    reasons[location] = [.dataTable(range)]
                } else if let shared = record.shared, shared.follower, shared.unknown {
                    reasons[location] = [.sharedFollower(master: shared.master)]
                } else if record.attributes["t"] == "array", record.arrayRange == nil {
                    // 即使文件漏了 ref、原文又恰好可以当标量解析，也不能当作支持数组求值。
                    reasons[location] = [.array(nil)]
                }
            }
            for (address, range) in sheet.lockedSharedFormulaRanges {
                reasons[FormulaLocation(sheet: i, address: address), default: []].append(.lockedSharedGroup(range))
            }
        }
        return reasons.sorted { $0.key < $1.key }.compactMap { location, causes in
            let sheet = sheets[location.sheet]
            guard let formula = sheet.cells[location.address]?.formula else { return nil }
            return FormulaIssue(sheetID: sheet.id, sheetName: sheet.name, sheetVisibility: sheet.visibility,
                                address: location.address, source: formula.source, reasons: causes,
                                arrayRange: formula.arrayRange, storedRecord: sheet.storedFormulas[location.address])
        }
    }

    /// 只看已经可以进求值器的语法树。这里发现的调用仍须重算，例如 IFERROR 可以接住内部函数的 #VALUE!。
    private static func staticCallIssue(_ node: FormulaNode) -> FormulaSupportReason? {
        switch node {
        case .call(let name, let arguments):
            guard let spec = FunctionLibrary.spec(named: name) else { return nil }
            if let issue = spec.argumentCountIssue(arguments.count) { return issue }
            if let issue = arguments.lazy.compactMap({ staticCallIssue($0) }).first { return issue }
            return spec.returnsArray?(arguments) == true ? .unsupportedArrayResult(function: name) : nil
        case .negate(let operand), .unaryPlus(let operand), .percent(let operand):
            return staticCallIssue(operand)
        case .binary(_, let left, let right):
            return staticCallIssue(left) ?? staticCallIssue(right)
        default:
            return nil
        }
    }
}
