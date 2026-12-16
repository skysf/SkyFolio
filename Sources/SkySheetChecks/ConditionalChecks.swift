import Foundation
@testable import SkySheetCore
import SkySheetFiles


@MainActor
func conditionalRegressionChecks() {
    criteriaExtentChecks()
    blankCriterionChecks()
    boundedCheck("criteriaShape")
    boundaryCriteriaChecks()
    conditionalClippingChecks()
    compiledCriteriaChecks()
}

@MainActor
func criteriaExtentChecks() {
    group("conditional: criteriaExtent") {
        checkEqual(evaluate("COUNTIF(A1:A3,\"\")", ["A1": "1"], at: "B1"), num("2"), "explicit trailing blanks")
        checkEqual(evaluate("COUNTIF(A1:A3,\"\")", ["A1": "1", "D9": "x"], at: "B1"), num("2"), "unrelated content")
        checkEqual(evaluate("COUNTIF(A:A,\"\")", ["A1": "1"], at: "B1"), num("1048575"), "whole column blanks stay sparse")
        checkEqual(evaluate("COUNTIFS(A:A,\"\",B:B,\"\")", ["A1": "1", "B2": "2"], at: "C1"), num("1048574"), "union of occupied positions")
        checkEqual(evaluate("COUNTIF(Data!A:XFD,\"\")", at: "A1", otherSheets: ["Data": ["A1": "1"]]),
                   num("17179869183"), "whole sheet blanks stay sparse")
        checkEqual(evaluate("AVERAGEIF(A1:A3,\"\",B1:B3)", ["A1": "1", "B2": "4", "B3": "8"], at: "C1"), num("6"), "average over blank criteria")
    }
}

@MainActor
func blankCriterionChecks() {
    group("conditional: blankCriterion") {
        checkEqual(evaluate("COUNTIFS(A1:A1,B1)", ["A1": "0"], at: "C1"), num("1"), "empty criterion reference is zero")
        checkValue("SUMIF(A1:A2,B1,C1:C2)", ["A1": "0", "A2": "2", "C1": "7", "C2": "8"], num("7"))
    }
}

@MainActor
func criteriaShapeChecks() {
    group("conditional: criteriaShape") {
        checkValue("COUNTIFS(A1:A2,\">0\",99,99)", ["A1": "1", "A2": "2"], .error(.value))
    }
}

@MainActor
func conditionalDependencyChecks() {
    group("conditional: expanded target dependencies are recalculated before their users") {
        let sheet = makeSheet("Data", id: 1, [
            "A1": "=SUMIF(B1:B2,1,INDEX(C1:C2,2))", "A2": "=AVERAGEIF(B1:B2,1,+INDEX(C1:C2,F1))",
            "A3": "=SUMIF(B1:B2,1,C2:C4)", "A4": "=AVERAGEIF(B1:B2,1,C2)",
            "B1": "1", "B2": "1", "C1": "2", "C2": "3", "C3": "=D3", "C4": "=A3+1",
            "D3": "5", "E1": "2", "F1": "=E1",
        ])
        var workbook = Workbook(sheets: [sheet])
        let cache = RecalcCache()
        let options = RecalcOptions(cache: cache)
        let initial = Recalculator.recalculate(&workbook, options: options)
        check(initial.circular.isEmpty, "unused trailing cells of a direct target do not create a dependency")
        func results() -> [CellValue?] { (0...3).map { workbook.sheets[0].cells[$0, 0]?.value } }
        checkEqual(results(), [.number(8), .number(4), .number(8), .number(4)], "first calculation includes C3")

        workbook.enter(.value(.number(13)), at: CellAddress(a1: "D3")!, sheet: 0)
        Recalculator.recalculate(&workbook, options: options)
        let edited = results()
        checkEqual(edited, [.number(16), .number(8), .number(16), .number(8)], "the first calculation after editing D3 is current")
        Recalculator.recalculate(&workbook, options: options)
        checkEqual(results(), edited, "recalculating again gives the same results")

        workbook.enter(.value(.number(1)), at: CellAddress(a1: "E1")!, sheet: 0)
        Recalculator.recalculate(&workbook, options: options)
        checkEqual(workbook.sheets[0].cells[1, 0]?.value, num("2.5"), "INDEX selector dependencies are also collected")
        checkEqual(cache.planBuilds, 1, "value edits keep the same dependency plan")
    }

    group("conditional: reference bounds handle columns, sheets and unknown targets") {
        let summary = makeSheet("Summary", id: 1, ["A1": "=AVERAGEIF(B1:C2,1,INDEX(Data!D3:E4,2,2))",
                                                  "B1": "1", "B2": "1", "C1": "1", "C2": "1"])
        let data = makeSheet("Data", id: 2, ["E4": "5", "E5": "9", "F4": "=G4", "F5": "=G5", "G4": "7", "G5": "11"])
        var workbook = Workbook(sheets: [summary, data])
        let unknown = CellAddress(a1: "A2")!
        workbook.sheets[0].cells[unknown] = Cell(formula: CellFormula(source: "SUMIF(B1:C2,1,INDEX(TargetName,1))",
                                                                    cachedValue: .number(17)))
        let report = Recalculator.recalculate(&workbook)
        checkEqual(workbook.sheets[0].cells[0, 0]?.value, .number(8), "both axes expand on the referenced sheet")
        checkEqual(workbook.sheets[0].cells[unknown]?.value, .number(17), "unknown target bounds preserve the cache")
        check(report.notRecalculated[FormulaLocation(sheet: 0, address: unknown)] != nil, "unknown target was marked unsupported")

        let oneCell = ["B1": "1", "B2": "1", "C2": "5", "C3": "=A1+1"]
        checkEqual(evaluate("SUMIF(INDEX(B1:B2,2),1,INDEX(C1:C2,2))", oneCell, at: "A1"), .number(5),
                   "an INDEX result in the criteria position gives a one-cell shape")
    }

    group("conditional: INDEX target distinguishes exact and potential cycles") {
        let cells = ["B1": "1", "B2": "1", "C1": "10", "C2": "20", "D1": "1"]
        checkEqual(evaluate("SUMIF(B1:B2,1,INDEX(C1:C2,1))", cells, at: "C3"), .number(30),
                   "a constant target starts at C1 and does not read C3")
        checkEqual(evaluate("AVERAGEIF(B1:B2,1,INDEX(C1:C2,1))", cells, at: "C3"), .number(15),
                   "AVERAGEIF also uses the exact start")
        checkEqual(evaluate("SUMIF(B1:B2,1,INDEX(C1:C2,2))", cells, at: "C3"), .error(.circular),
                   "an exact target starting at C2 still reads C3")
        checkEqual(evaluate("SUMIF(B1:B2,1,INDEX(C1:D1,1.9,))", cells, at: "C3"),
                   .number(30), "a single row and an omitted column use the truncated row argument as column")

        let address = CellAddress(a1: "C3")!
        let location = FormulaLocation(sheet: 0, address: address)
        var sheet = makeSheet("Data", id: 1, cells)
        sheet.cells[address] = Cell(formula: CellFormula(source: "SUMIF(B1:B2,1,INDEX(C1:C2,D1))", cachedValue: .number(30)))
        var workbook = Workbook(sheets: [sheet])
        let cache = RecalcCache()
        let options = RecalcOptions(cache: cache)
        let first = Recalculator.recalculate(&workbook, options: options)
        check(first.circular.isEmpty && first.notRecalculated[location] != nil, "a possible self-reference defers the formula")
        checkEqual(workbook.sheets[0].cells[address]?.value, .number(30), "the uncertain target keeps Excel's cache")
        workbook.enter(.value(.number(2)), at: CellAddress(a1: "D1")!, sheet: 0)
        let second = Recalculator.recalculate(&workbook, options: options)
        check(second.circular.isEmpty && second.notRecalculated[location] != nil, "a changed selector still uses the safe plan")
        checkEqual(cache.planBuilds, 1, "changing the selector does not rebuild the plan")
        let (_, reread) = try save(workbook, source: nil, baseline: nil)
        checkEqual(reread.workbook.sheets[0].cells[address]?.formula?.cachedValue, .number(30), "the possible cycle saves the original cache")
    }

    group("conditional: a potential edge cannot mask a definite cycle") {
        let sheet = makeSheet("Data", id: 1, [
            "A1": "=SUMIF(B1:B2,1,INDEX(C1:C2,F1))+E1", "E1": "=A1", "F1": "1",
            "B1": "1", "B2": "1", "C1": "10", "C2": "20", "C3": "=A1",
        ])
        var workbook = Workbook(sheets: [sheet])
        let report = Recalculator.recalculate(&workbook)
        let definite = Set(["A1", "E1"].map { FormulaLocation(sheet: 0, address: CellAddress(a1: $0)!) })
        checkEqual(report.circular, definite, "the full graph contains a separately provable cycle")
        let possible = FormulaLocation(sheet: 0, address: CellAddress(a1: "C3")!)
        check(report.notRecalculated[possible] != nil, "the cell connected by a possible target is deferred")
    }
}

@MainActor
func boundaryCriteriaChecks() {
    group("conditional: boundaryCriteria") {
        let cells = ["A1": "1", "A2": "=\"\"", "B1": "10", "B2": "20", "B3": "30"]
        checkValue("COUNTIF(A1:A4,\"\")", cells, num("3"))
        checkValue("COUNTIF(A1:A4,\"<>\")", cells, num("2"))
        checkValue("SUMIF(A1:A4,\"\",B1:B4)", cells, num("50"))
        checkValue("SUMIFS(B1:B4,A1:A4,\"\")", cells, num("50"))
        checkValue("AVERAGEIFS(B1:B4,A1:A4,\"\")", cells, num("25"))
        checkValue("SUMIF(A1:A3,\"\",B1)", cells, num("50"))
        checkValue("AVERAGEIF(A1:A3,\"\",B1)", cells, num("25"))
        checkValue("SUMIFS(B1:B4,A1:A3,\"\")", cells, .error(.value))
        checkValue("AVERAGEIFS(B1:B4,A1:A3,\"\")", cells, .error(.value))
        checkValue("COUNTIFS(A1:A3,\"\",B1:B2,\">0\")", cells, .error(.value))
        checkValue("COUNTIFS(99,99,A1:A2,\">0\")", cells, .error(.value))
        checkValue("SUMIF(A1:A3,\"\",99)", cells, .error(.value))
        checkValue("COUNTIF(3:3,\"\")", ["A3": "1"], num("16383"))
        checkValue("COUNTIFS(A1:B2,\"\",C1:D2,\"\")", ["A1": "x", "D2": "y"], num("2"))
        checkEqual(evaluate("COUNTIFS(A1:A2,\"\",Other!B1:B2,\"\")", ["A1": "x"], otherSheets: ["Other": [:]]), num("1"), "cross-sheet blanks")
        checkValue("SUMIF(A1:A3,\"\",B1:B3)", ["A1": "1", "B2": "=#N/A"], .error(.na))
        checkValue("SUMIF(A1:A3,\"\",B1:B3)", ["A1": "1", "B1": "=#N/A", "B2": "3"], num("3"))
    }
}

@MainActor
func conditionalClippingChecks() {
    group("conditional: shifted sum range clipped at worksheet edge") {
        checkValue("SUMIF(A:A,\"x\",B2:B10)", ["A1": "x", "A2": "x", "B2": "5", "B3": "7"], num("12"))
        checkValue("AVERAGEIF(A:A,\"x\",B2:B10)", ["A1": "x", "A2": "x", "B2": "5", "B3": "7"], num("6"))
        checkValue("SUMIF(1:1,\"x\",B2)", ["A1": "x", "B1": "x", "B2": "5", "C2": "7"], num("12"))
        checkValue("SUMIF(A1:B2,\"x\",XFD1048575)", ["A1": "x", "A2": "x", "B1": "x", "XFD1048575": "5", "XFD1048576": "7"], num("12"))
        checkValue("COUNTIFS(A1:A4,\"<>\",B1:B4,\">0\")", ["A1": "1", "A2": "=\"\"", "B1": "1", "B2": "2", "B3": "3"], num("2"))
    }
}

@MainActor
func compiledCriteriaChecks() {
    group("conditional: compiled criteria preserve wildcard semantics") {
        let cells = ["A1": "c7", "A2": "C7", "A3": "c*", "A4": "c?", "A5": "c~", "A6": "c77", "A7": "straße", "A8": "STRASSE", "A9": "e\u{0301}"]
        for (criterion, count) in [("c7", 2), ("c~7", 2), ("c~*", 1), ("c~?", 1), ("c~", 1), ("c?", 5), ("c*", 6), ("straße", 1), ("é", 1)] {
            checkValue("COUNTIF(A1:A9,\"\(criterion)\")", cells, .number(Decimal(count)))
        }
    }
}
