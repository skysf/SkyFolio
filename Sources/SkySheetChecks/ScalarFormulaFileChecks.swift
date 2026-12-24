import Foundation
@testable import SkySheetCore
import SkySheetFiles

@MainActor
func scalarFormulaFileChecks() {
    group("xlsx formulas: SUBTOTAL preserves filtered Excel caches") {
        let filter = "<autoFilter ref=\"A1:A3\"><filterColumn colId=\"0\"><filters><filter val=\"10\"/></filters></filterColumn></autoFilter>"
        let data = try namespacedPackage(sheetBody: """
            <sheetData>
              <row r="1"><c r="A1" t="inlineStr"><is><t>Amount</t></is></c>
                <c r="C1"><f>SUBTOTAL(9,A2:A3)</f><v>10</v></c>
                <c r="D1"><f>SUBTOTAL(109,A2:A3)</f><v>110</v></c>
                <c r="E1"><f>SUBTOTAL(9,A2)</f><v>0</v></c>
                <c r="F1"><f>IFERROR(SUBTOTAL(A4,A2:A3),999)</f><v>10</v></c>
                <c r="G1"><f>SUBTOTAL(9,Q1)</f></c>
                <c r="H1"><f>IFERROR(IFNA(G1,0),999)</f><v>10</v></c>
                <c r="I1"><f>H1+1</f><v>11</v></c>
                <c r="J1"><f>IFERROR(SUM(G1:G2),999)</f><v>10</v></c>
                <c r="K1"><f>IF(FALSE,G1,7)</f></c>
                <c r="L1"><f>SUBTOTAL(109,G1)</f></c>
                <c r="M1"><f>SUBTOTAL(109,H3)</f></c>
                <c r="N1"><f>IFERROR(H3,999)</f><v>10</v></c>
                <c r="O1"><f>IFERROR(P1,999)</f></c>
                <c r="P1"><f>#NAME?</f></c>
                <c r="Q1"><f>IF([1]Ledger!A1,SUBTOTAL(9,A2:A3),0)</f><v>10</v></c>
              </row>
              <row r="2"><c r="A2"><v>10</v></c></row>
              <row r="3" hidden="1"><c r="A3"><v>100</v></c><c r="H3"><f>G1</f></c></row>
              <row r="4"><c r="A4"><v>9</v></c></row>
            </sheetData>\(filter)
            """)
        let original = try XLSXReader.readDocument(data)
        var workbook = original.workbook
        let c1 = CellAddress(a1: "C1")!, d1 = CellAddress(a1: "D1")!, e1 = CellAddress(a1: "E1")!
        let f1 = CellAddress(a1: "F1")!, g1 = CellAddress(a1: "G1")!, c2 = CellAddress(a1: "C2")!
        let h1 = CellAddress(a1: "H1")!, i1 = CellAddress(a1: "I1")!, j1 = CellAddress(a1: "J1")!
        let h3 = CellAddress(a1: "H3")!, n1 = CellAddress(a1: "N1")!
        let cache = RecalcCache()
        let options = RecalcOptions(cache: cache)
        checkEqual(workbook.sheets[0].filteredRows, [1...2], "the active filter's rows are known on open")
        checkEqual(workbook.sheets[0].cells[c1]?.formula?.cachedValue, .number(10), "original Excel cache")

        let report = Recalculator.recalculate(&workbook, options: options)
        check(report.notRecalculated[FormulaLocation(sheet: 0, address: g1)]?.contains("nested subtotal") == true,
              "an unreadable nested subtotal keeps the original cache with a reason")
        checkEqual(workbook.sheets[0].cells[c1]?.value, .number(10), "code 9 leaves out the filtered row, as Excel does")
        checkEqual(workbook.sheets[0].cells[c1]?.formula?.status, .calculated, "and is calculated, not copied from the file")
        checkEqual(workbook.sheets[0].cells[d1]?.value, .number(10), "code 109 recalculates from visible rows")
        checkEqual(workbook.sheets[0].cells[d1]?.formula?.status, .calculated, "code 109 is calculated")
        checkEqual(workbook.sheets[0].cells[e1]?.value, .number(10), "range without hidden rows can be calculated")
        checkEqual(workbook.sheets[0].cells[f1]?.value, .number(10), "a function number read from a cell works too")
        checkEqual(workbook.sheets[0].cells[g1]?.value, .error(.name), "no cache uses the normal on-screen placeholder")
        for address in [h1, j1, n1, h3] {
            check(report.notRecalculated[FormulaLocation(sheet: 0, address: address)]?.contains("no cached value") == true,
                  "\(address.a1) defers when it reads a formula without a usable cache")
        }
        for address in [h1, j1, n1] {
            checkEqual(workbook.sheets[0].cells[address]?.value, .number(10), "\(address.a1) preserves the cache through IFERROR")
        }
        checkEqual(workbook.sheets[0].cells[i1]?.value, .number(11), "a downstream formula can use H1's Excel cache")
        checkEqual(workbook.sheets[0].cells[i1]?.formula?.status, .calculated, "reading a usable cache allows recalculation")
        for (address, expected) in [("K1", 7), ("L1", 0), ("M1", 0), ("O1", 999)] {
            let cell = workbook.sheets[0].cells[CellAddress(a1: address)!]
            checkEqual(cell?.value, .number(Decimal(expected)), "\(address) skips deferred cells or handles a real error")
            checkEqual(cell?.formula?.status, .calculated, "\(address) can be recalculated")
        }
        for expression in ["IFERROR(IFNA(G1,0),999)", "IFERROR(SUM(G1:G2),999)"] {
            if case .unsupported(let reason) = FormulaEvaluation.evaluate(expression, in: workbook, sheet: 0) {
                check(reason.contains("Data!G1"), "single-formula evaluation explains which cache is missing")
            } else {
                fail("\(expression) must report G1's missing cache")
            }
        }
        checkEqual(FormulaEvaluation.evaluate("H1+1", in: workbook, sheet: 0), .value(.number(11)),
                   "single-formula evaluation can use a deferred formula's Excel cache")
        checkEqual(FormulaEvaluation.evaluate("SUBTOTAL(9,Data!A2:A3)", in: workbook, sheet: 0), .value(.number(10)),
                   "single-formula evaluation follows the filter too")
        var crossSheet = workbook
        _ = try crossSheet.addSheet(named: "Summary")
        checkEqual(FormulaEvaluation.evaluate("SUBTOTAL(109,INDEX(Data!A2:A3,2))", in: crossSheet, sheet: 1), .value(.number(0)),
                   "INDEX into the filtered sheet still identifies the hidden row")
        checkEqual(FormulaEvaluation.evaluate("SUBTOTAL(9,INDEX(Data!A2:A3,2))", in: crossSheet, sheet: 1), .value(.number(0)),
                   "a referenced sheet's filter applies through INDEX")

        let baseline = workbook
        workbook.enter(.value(.number(7)), at: c2, sheet: 0)
        check(workbook.finishEditing(since: baseline, author: .user, cache: cache) == nil, "unrelated edit succeeded")
        let (write, reread) = try save(workbook, source: original.source, baseline: baseline)
        let saved = reread.workbook.sheets[0]
        check(saved.filteredRows == [1...2] && saved.isHidden(.rows, 2), "filter and hidden row survived saving")
        checkEqual(saved.cells[c2]?.value, .number(7), "unrelated edit was saved")
        for address in [c1, d1, e1, f1, h1, j1, n1] {
            checkEqual(saved.cells[address]?.formula?.cachedValue, .number(10), "\(address.a1) persisted the correct cache")
        }
        checkEqual(saved.cells[i1]?.formula?.cachedValue, .number(11), "I1 persisted the result derived from H1's cache")
        checkEqual(saved.cells[g1]?.formula?.cachedValue, nil, "a missing cache stays absent in the file")
        checkEqual(saved.cells[h3]?.formula?.cachedValue, nil, "a downstream formula without a cache also stays uncached")
        let xml = String(decoding: try zipContents(write.data)["xl/worksheets/sheet1.xml"] ?? Data(), as: UTF8.self)
        check(xml.contains(filter), "original filter rules are preserved verbatim")
        var reopened = reread.workbook
        Recalculator.recalculate(&reopened)
        checkEqual(reopened.sheets[0].cells[c1]?.value, .number(10), "reopening again preserves the Excel total")
        checkEqual(reopened.sheets[0].cells[h1]?.value, .number(10), "reopening retains H1's Excel cache")
        checkEqual(reopened.sheets[0].cells[i1]?.value, .number(11), "I1 recalculates using H1's cache after reopening")

        let beforeCodeChange = workbook
        workbook.enter(.value(.number(109)), at: CellAddress(a1: "A4")!, sheet: 0)
        check(workbook.finishEditing(since: beforeCodeChange, author: .user, cache: cache) == nil, "selector edit succeeded")
        checkEqual(workbook.sheets[0].cells[f1]?.formula?.status, .calculated, "reused plan checks the new function number")
        checkEqual(cache.planBuilds, 1, "editing the selector and unrelated cell reuse the plan")

        let copied = try workbook.copySheet(0)
        Recalculator.recalculate(&workbook)
        let (_, afterCopy) = try save(workbook, source: reread.source, baseline: reread.workbook)
        checkEqual(afterCopy.workbook.sheets[0].filteredRows, [1...2], "copying preserves the original sheet's filter")
        checkEqual(afterCopy.workbook.sheets[copied].filteredRows, [], "the copied sheet has no filter rules")
        check(afterCopy.workbook.sheets[copied].isHidden(.rows, 2), "the copied sheet's hidden row survives saving")
        checkEqual(afterCopy.workbook.sheets[copied].cells[c1]?.formula?.cachedValue, .number(110),
                   "the copy includes its manually hidden row for code 9")
    }

    group("xlsx formulas: all nine scalar functions round trip") {
        let cases: [(String, String, CellValue)] = [
            ("IFNA(#N/A,7)", "_xlfn.IFNA(#N/A,7)", .number(7)),
            ("SWITCH(2,1,3,2,5)", "_xlfn.SWITCH(2,1,3,2,5)", .number(5)),
            ("HLOOKUP(4,A1:B2,2,FALSE)", "HLOOKUP(4,A1:B2,2,FALSE)", .number(6)),
            ("TRIM(\"  a   b \" )", "TRIM(\"  a   b \" )", .text("a b")),
            ("FIND(\"B\",\"aB\")", "FIND(\"B\",\"aB\")", .number(2)),
            ("SUBSTITUTE(\"aa\",\"a\",\"b\",2)", "SUBSTITUTE(\"aa\",\"a\",\"b\",2)", .text("ab")),
            ("WEEKDAY(61,2)", "WEEKDAY(61,2)", .number(4)),
            ("MEDIAN(A1:B2)", "MEDIAN(A1:B2)", .number(6)),
            ("SUBTOTAL(9,A1:B2)", "SUBTOTAL(9,A1:B2)", .number(24)),
        ]
        var worksheet = makeSheet("Scalars", id: 1, ["A1": "4", "B1": "8", "A2": "6", "B2": "6"])
        for (row, (source, _, _)) in cases.enumerated() {
            worksheet.cells[row, 3] = Cell(formula: CellFormula(source: source))
        }
        var workbook = Workbook(sheets: [worksheet])
        Recalculator.recalculate(&workbook)
        let (_, reread) = try save(workbook, source: nil, baseline: nil)
        var reopened = reread.workbook
        for (row, (_, stored, result)) in cases.enumerated() {
            let formula = reopened.sheets[0].cells[row, 3]?.formula
            checkEqual(formula?.source, stored, "\(stored) in the saved xlsx")
            checkEqual(formula?.cachedValue, result, "\(stored) has the correct cache")
        }
        Recalculator.recalculate(&reopened)
        for (row, (_, stored, result)) in cases.enumerated() {
            checkEqual(reopened.sheets[0].cells[row, 3]?.formula?.status, .calculated, "\(stored) recalculates")
            checkEqual(reopened.sheets[0].cells[row, 3]?.value, result, "\(stored) gives the same result after reopening")
        }
    }
}
