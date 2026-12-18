import Foundation
import SkySheetCore
import SkySheetFiles

/// M1 的验收线（设计 5.6 节）：读 Fixtures/loan.xlsx、整本重算，124 个公式逐个和文件里存的缓存值比。
/// 样例是编造的数据（2026-12-18），缓存值由 scripts/fixtures/recalc-loan.py 另用 Python 算出，不经过我们的引擎。
///
/// 容差分两档：普通公式 1e-13（缓存值只存 15 位有效数字，我们用 Decimal 算得更准，差在第 15 位以后）；
/// 公式原文里直接写了 RATE( 的放宽到 1e-9：两边都是迭代解，原来腾讯文档算的缓存值和精确解最多差约 6.6e-11，这档容差留着。
/// 只是间接引用 RATE 结果的公式按普通档比：现在的缓存值是精确解，实测差在 1e-14 以内。
/// 每个公式格都必须带缓存值：少了一个就算失败，免得样例被改坏时悄悄少比。
@MainActor
func goldenLoanChecks() {
    guard let workbook = loadLoanFixture() else { return }

    group("golden: loan.xlsx reads as written") {
        checkEqual(workbook.sheets.map(\.name), ["Loan"], "sheets")
        let sheet = workbook.sheets[0]
        func value(_ a1: String) -> CellValue? { sheet.cells[CellAddress(a1: a1)!]?.value }
        checkEqual(value("A1"), .text("贷款类型"), "A1")
        checkEqual(value("B3"), num("612300"), "B3")
        checkEqual(value("Q1"), num("24"), "Q1")
        checkEqual(value("O4"), .text("每月15日，到期2050年6月15日"), "O4")
        checkEqual(sheet.cells[CellAddress(a1: "J5")!]?.formula?.source, "RATE(C5,-F5,B5)*12", "J5 formula")
        checkEqual(sheet.frozen, FrozenPanes(rows: 1, columns: 1), "frozen first row and column")
        checkEqual(sheet.columns.first { $0.first == 13 }?.width, 60, "column N width")
        checkEqual(sheet.tabColor, "FFFFFFFF", "tab color")
        let formulas = sheet.cells.entries(in: CellRange(a1: "A1:AG212")!).filter { $0.value.formula != nil }
        checkEqual(formulas.count, 124, "formula cells")
    }

    group("golden: recalculated values match the cached ones") {
        var recalculated = workbook
        let report = Recalculator.recalculate(&recalculated, options: RecalcOptions(today: checkToday))
        checkEqual(report.calculated, 124, "all formulas calculated")
        checkEqual(report.notRecalculated.count, 0, "nothing left uncalculated: \(report.notRecalculated)")
        checkEqual(report.circular.count, 0, "no cycles")

        var worst = (plain: 0.0, plainAt: "", rate: 0.0, rateAt: "")
        var compared = 0
        recalculated.sheets[0].cells.forEach { address, cell in
            guard let formula = cell.formula else { return }
            guard let cached = formula.cachedValue else {
                fail("\(address.a1) =\(formula.source): the fixture has no cached value")
                return
            }
            compared += 1
            guard case .number(let expected) = cached, case .number(let actual) = cell.value else {
                checkEqual(cell.value, cached, "\(address.a1) =\(formula.source)")
                return
            }
            let error = DecimalMath.double(abs(actual - expected)) / max(abs(DecimalMath.double(expected)), 1e-300)
            let iterative = formula.source.uppercased().contains("RATE(")
            check(error <= (iterative ? 1e-9 : 1e-13),
                  "\(address.a1) =\(formula.source): got \(actual), cached \(expected), relative error \(error)")
            if iterative, error > worst.rate { worst.rate = error; worst.rateAt = address.a1 }
            if !iterative, error > worst.plain { worst.plain = error; worst.plainAt = address.a1 }
        }
        checkEqual(compared, 124, "formulas compared with a cached value")
        print("golden: worst relative error \(worst.plain) at \(worst.plainAt) (plain), \(worst.rate) at \(worst.rateAt) (RATE)")
    }

    group("golden: display text") {
        let sheet = workbook.sheets[0]
        let expected = ["G2": "0.2060%", "I2": "2.47%", "J5": "4.251%", "K2": "¥26,318.40 ", "D3": "1700.83",
                        "E3": "1409.070", "E5": "74.80 ", "B10": "¥7,354.91 ", "B3": "612300", "A2": "甲行装修贷"]
        for (a1, text) in expected.sorted(by: { $0.key < $1.key }) {
            guard let cell = sheet.cells[CellAddress(a1: a1)!] else {
                fail("\(a1) missing")
                continue
            }
            let code = workbook.styles.formatCode(forStyle: cell.styleIndex)
            checkEqual(ValueFormatter.format(cell.value, code: code).text, text, "\(a1) with \(code)")
        }
    }
}

@MainActor
private func loadLoanFixture() -> Workbook? {
    do {
        return try XLSXReader.read(contentsOf: fixtureURL("loan.xlsx"))
    } catch {
        group("golden: loan.xlsx") { fail("could not read the fixture: \(error)") }
        return nil
    }
}
