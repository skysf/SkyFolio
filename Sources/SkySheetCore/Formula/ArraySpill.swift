import Foundation

/// 数组公式的结果怎么铺到格子里。
///
/// 铺出去的格子在模型里是普通的值加一个标记（`Cell.isSpilled`），所以显示、选区合计、别的公式读它们都不用另写一份。
/// 每次重算先把上次铺的清掉，再按这次的大小重新铺；用户在铺到的地方输入了东西，那一格没有标记，就是挡住了。
extension RecalcState {
    static let blocked = CellError.other("#SPILL!")

    /// 清掉上一次铺出来的格子（样式留着）。算不了的数组公式照旧显示文件里的结果，它铺的那些不清；
    /// 可是起始格的公式换过、已经不占那一片了的，留着就成了没有主人的旧结果，照清。
    func clearSpills(keeping kept: (FormulaLocation) -> Bool) {
        for index in workbook.sheets.indices where !workbook.sheets[index].spills.isEmpty {
            for (anchor, range) in workbook.sheets[index].spills {
                let location = FormulaLocation(sheet: index, address: anchor)
                if kept(location), workbook.sheets[index].cells[anchor]?.formula?.arrayRange == range { continue }
                clearSpill(at: location)
            }
        }
    }

    func clearSpill(at location: FormulaLocation) {
        guard let range = workbook.sheets[location.sheet].spills.removeValue(forKey: location.address) else { return }
        for (address, cell) in workbook.sheets[location.sheet].cells.entries(in: range) where cell.isSpilled {
            workbook.sheets[location.sheet].cells[address] = cell.styleIndex == 0 ? nil : Cell(styleIndex: cell.styleIndex)
        }
        usedRanges[location.sheet] = nil
    }

    /// 求值时才发现算不了：把清掉的那块照原样放回去。
    func restoreSpill(at location: FormulaLocation) {
        guard let range = original.sheets[location.sheet].spills[location.address],
              original.sheets[location.sheet].cells[location.address]?.formula?.arrayRange == range else { return }
        for (address, cell) in original.sheets[location.sheet].cells.entries(in: range) where cell.isSpilled {
            workbook.sheets[location.sheet].cells[address] = cell
        }
        workbook.sheets[location.sheet].spills[location.address] = range
    }

    /// 铺开一个数组公式的结果，返回起始格自己的值和占的区域。
    func spill(_ grid: Grid, at location: FormulaLocation, as kind: RecalcPlan.ArrayKind) -> (value: CellValue, range: CellRange) {
        let anchor = location.address
        switch kind {
        case .fixed(let range):
            // 老式数组公式的区域是写死的：结果只有一行（一列）就铺满，不够大的地方是 #N/A，多出来的不要。
            write(range, at: location) { grid.broadcast($0, $1) }
            return (Self.shown(grid[0, 0]), range)
        case .dynamic:
            guard !grid.isSingle else { return (Self.shown(grid[0, 0]), CellRange(anchor)) }
            let end = CellAddress(row: anchor.row + grid.rows - 1, column: anchor.column + grid.columns - 1)
            guard end.row < CellAddress.maxRows, end.column < CellAddress.maxColumns else { return (.error(Self.blocked), CellRange(anchor)) }
            let range = CellRange(anchor, end)
            guard isFree(range, on: workbook.sheets[location.sheet], anchor: anchor) else { return (.error(Self.blocked), CellRange(anchor)) }
            write(range, at: location) { grid[$0, $1] }
            return (Self.shown(grid[0, 0]), range)
        }
    }

    /// 要铺的地方得是空的：有内容、有公式、别的数组已经铺到、合并过的格子、Excel 表格里面，都不行。
    private func isFree(_ range: CellRange, on sheet: Sheet, anchor: CellAddress) -> Bool {
        !sheet.merges.contains { $0.intersection(range) != nil } && !sheet.tables.contains { $0.range.intersection(range) != nil }
            && !sheet.cells.entries(in: range).contains { $0.address != anchor && ($0.value.formula != nil || $0.value.value != .empty) }
    }

    private func write(_ range: CellRange, at location: FormulaLocation, _ value: (Int, Int) -> CellValue) {
        guard range.start != range.end else { return }
        for row in 0..<range.rowCount {
            for column in 0..<range.columnCount {
                let address = CellAddress(row: range.start.row + row, column: range.start.column + column)
                guard address != location.address else { continue }
                var cell = Cell(value: Self.shown(value(row, column)),
                                styleIndex: workbook.sheets[location.sheet].cells[address]?.styleIndex ?? 0)
                cell.isSpilled = true
                workbook.sheets[location.sheet].cells[address] = cell
                spillsChanged = spillsChanged || original.sheets[location.sheet].cells[address]?.value != cell.value
            }
        }
        workbook.sheets[location.sheet].spills[location.address] = range
        usedRanges[location.sheet] = nil
    }

    /// 空格子铺出来是 0，和 `=A1` 引用空格子一样。
    private static func shown(_ value: CellValue) -> CellValue { value == .empty ? .number(0) : value }
}

extension Sheet {
    /// 铺到这一格的数组公式写在哪。
    public func spillAnchor(of address: CellAddress) -> CellAddress? {
        guard cells[address]?.isSpilled == true else { return nil }
        return spills.first { $0.value.contains(address) }?.key
    }

    /// 插删行列、挪格子之前：铺出来的先收起来，数组公式只剩起始格，之后重算会重新铺。老式数组公式的区域是写死的，不动；
    /// 我们算不了的动态数组也不动：重算铺不回来，文件里存着的结果就丢了，只能当成写死的一整块跟着挪。
    mutating func collapseSpills() {
        for (anchor, range) in spills {
            guard let formula = cells[anchor]?.formula, formula.isDynamicArray else { continue }
            if case .notRecalculated = formula.status { continue }
            for (address, cell) in cells.entries(in: range) where cell.isSpilled {
                cells[address] = cell.styleIndex == 0 ? nil : Cell(styleIndex: cell.styleIndex)
            }
            cells[anchor]?.formula?.arrayRange = CellRange(anchor)
            spills[anchor] = nil
        }
    }
}
