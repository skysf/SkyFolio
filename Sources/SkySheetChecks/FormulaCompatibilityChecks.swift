import Foundation
@testable import SkySheetCore
import SkySheetFiles

@MainActor
func formulaCompatibilityChecks() {
    group("formula support: the catalog uses the evaluator's registrations") {
        let groups = FunctionLibrary.groups
        checkEqual(groups.map(\.category), groups.map(\.category).sorted(), "categories in alphabetical order")
        checkEqual(groups.flatMap(\.names).sorted(), FunctionLibrary.names, "every function occurs in exactly one group")
        checkEqual(FunctionLibrary.names.count, 86, "catalog includes the nine scalar functions")
        for group in groups {
            checkEqual(group.names, group.names.sorted(), group.category)
            check(!group.names.isEmpty, group.category)
        }
        check(groups.first { $0.category == "Statistical" }?.names.contains("SUM") == true, "existing SUM family")
        check(groups.first { $0.category == "Financial" }?.names.contains("PMT") == true, "existing PMT family")
    }

    group("formula support: scalar calls and conditional INDEX targets") {
        var exact = makeSheet("Exact", id: 1, ["B1": "1", "B2": "1", "C1": "10", "C2": "20",
            "C3": "=SUMIF(B1:B2,1,INDEX(C1:C2,1))", "E1": "=SWITCH(1,1,7)", "E2": "=SWITCH(2,1,7,8)",
            "E3": "=IFNA(#N/A,7)", "E4": "=HLOOKUP(1,B1:C2,2,FALSE)", "E5": "=TRIM(\" a \" )",
            "E6": "=FIND(\"a\",\"ab\")", "E7": "=SUBSTITUTE(\"a\",\"a\",\"b\")", "E8": "=WEEKDAY(61)",
            "E9": "=MEDIAN(C1:C2)", "E10": "=SUBTOTAL(9,C1:C2)"])
        let address = CellAddress(a1: "C3")!
        let cache = RecalcCache()
        let cold = FormulaParseCache.shared.entryCount
        check(Workbook(sheets: [exact]).formulaIssues(cache: cache).isEmpty, "both SWITCH arities and scalar INDEX are supported")
        exact.cells[address]?.formula?.source = "SUMIF(B1:B2,1,INDEX(C1:C2,D1))"
        exact.cells[address]?.formula?.cachedValue = .number(30)
        let workbook = Workbook(sheets: [exact])
        checkEqual(workbook.formulaIssues(cache: cache).first?.reasons, [.possibleIndexCycle], "a possible cycle has its own diagnostic")
        checkEqual([cache.planBuilds, FormulaParseCache.shared.entryCount], [0, cold], "the diagnostic leaves the recalc caches alone")
        checkEqual(workbook.sheets[0].cells[address]?.formula?.status, .pending, "inspection does not change formula status")
    }

    group("formula support: pending formulas, syntax and cross-sheet cycles") {
        let cases: [(String, FormulaSupportReason)] = [
            ("sum(_xlfn._xlws.Sort(A1:A2))", .function("SORT")),
            ("Table1[Amount]", .syntax(.unsupported("structured reference Table1[…]"))),
            ("[@Amount]", .syntax(.unsupported("bracketed reference (structured table or external workbook reference)"))),
            ("@A1", .syntax(.unsupported("implicit-intersection operator (@)"))),
            ("sum({1,2})", .syntax(.unsupported("array constant"))),
            ("A1#", .syntax(.unsupported("dynamic array spill operator (#)"))),
            ("#bogus", .syntax(.unexpectedCharacter("#"))), ("\"abc", .syntax(.unterminatedText)),
            ("1+?", .syntax(.unexpectedCharacter("?"))), ("SUM(1,", .syntax(.unexpectedEnd)),
            ("PMT(1)", .argumentCount("PMT", 3...5, 1)), ("Amount*2", .definedName("Amount")),
            ("Absent!A1", .missingSheet("Absent")), ("A1:INDEX(C1:C2,1)", .dynamicRange),
        ]
        var sheet = Sheet(id: 8, name: "Input")
        for (i, entry) in cases.enumerated() {
            sheet.cells[i, 1] = Cell(formula: CellFormula(source: entry.0, cachedValue: .number(32)))
        }
        sheet.cells[0, 0] = Cell(formula: CellFormula(source: "Other!A1"))
        sheet.cells[0, 2] = Cell(formula: CellFormula(source: "_xlfn.SUM(1,2)"))
        sheet.cells[1, 2] = Cell(formula: CellFormula(source: "1/0"))
        sheet.cells[2, 2] = Cell(formula: CellFormula(source: "#SPILL!"))
        sheet.cells[3, 2] = Cell(formula: CellFormula(source: "\"Table1[A] @ #\""))
        let other = makeSheet("Other", id: 4, ["A1": "=Input!A1"])
        let workbook = Workbook(sheets: [sheet, other])
        let issues = workbook.formulaIssues()
        checkEqual(issues.count, cases.count + 2, "valid formulas and evaluated Excel errors stay out")
        checkEqual(issues.first?.reasons, [.circular])
        checkEqual(issues.last?.sheetName, "Other", "workbook order, independent of sheet ID")
        checkEqual(issues.last?.reasons, [.circular])
        checkEqual(workbook.formulaIssues(sheet: 1).map(\.source), ["Input!A1"], "cross-sheet cycles survive filtering")
        for (i, entry) in cases.enumerated() {
            let address = CellAddress(row: i, column: 1)
            let item = issues.first { $0.sheetID == 8 && $0.address == address }
            checkEqual(item?.source, entry.0, "exact source at \(address)")
            checkEqual(item?.reasons, [entry.1], entry.0)
            checkEqual(FormulaEvaluation.evaluate("=" + entry.0, in: workbook, sheet: 0), .unsupported(entry.1.english),
                       "evaluate agrees with preflight")
        }
        checkEqual(workbook.sheets[0], sheet, "preflight keeps pending status, original source, value and cache")
    }

    group("formula support: distinguish stored Excel records and locked shared members") {
        let workbook = try XLSXReader.readDocument(storedFormulaWorkbook()).workbook
        let issues = workbook.formulaIssues()
        checkEqual(issues.map { $0.address.a1 }, ["B1", "E1", "B2", "E2", "H2", "B3"], "sparse, row-major, one issue per cell")
        let byCell = Dictionary(uniqueKeysWithValues: issues.map { ($0.address.a1, $0) })
        let locked = FormulaSupportReason.lockedSharedGroup(CellRange(a1: "B1:B3")!)
        checkEqual(byCell["B1"]?.reasons, [.syntax(.unsupported("structured reference Table1[…]")), locked])
        checkEqual(byCell["B2"]?.reasons, [.sharedFollower(master: CellAddress(a1: "B1")), locked])
        checkEqual(byCell["B2"]?.source, "", "the master text never replaces a missing follower formula")
        checkEqual(byCell["E2"]?.reasons, [.syntax(.unsupported("structured reference Table1[…]"))], "known follower")
        checkEqual(byCell["H2"]?.reasons, [.dataTable(CellRange(a1: "H2:H3")!)])
        checkEqual(workbook.sheets[0].cells[1, 1]?.formula?.cachedValue, .number(5), "Excel cache retained")

        let data = try namespacedPackage(sheetBody: """
            <sheetData><row r="1"><c r="A1"><f t="shared" si="7"/><v>9</v></c>\
            <c r="B1"><f t="array" ref="B1:B2">SUM(A1:A2)</f><v>3</v></c>\
            <c r="C1"><f t="array">SUM(A1:A2)</f><v>3</v></c></row></sheetData>
            """)
        var imported = try XLSXReader.readDocument(data).workbook
        let more = imported.formulaIssues()
        checkEqual(more.map(\.reasons), [[.sharedFollower(master: nil), .lockedSharedGroup(CellRange(a1: "A1")!)],
                                         [.array(CellRange(a1: "B1:B2"))], [.array(nil)]])
        imported.sheets[0].storedFormulas[CellAddress(a1: "A1")!]?.replaced = true
        imported.sheets[0].cells[0, 2]?.formula?.source = "1+2"
        checkEqual(imported.formulaIssues().map(\.reasons), [[.syntax(.unexpectedEnd)], [.array(CellRange(a1: "B1:B2"))]],
                   "retired and mismatched metadata no longer describes a formula")
    }

    group("formula support: paired calls share their count rules with the evaluator") {
        let cases: [(String, String, Int, Int)] = [
            ("IFS(TRUE,1,FALSE)", "IFS", 0, 3), ("COUNTIFS(A1:A2,1,B1:B2)", "COUNTIFS", 0, 3),
            ("SUMIFS(A1:A2,B1:B2,1,C1:C2)", "SUMIFS", 1, 4),
            ("AVERAGEIFS(A1:A2,B1:B2,1,C1:C2)", "AVERAGEIFS", 1, 4),
        ]
        for (source, function, leading, count) in cases {
            var workbook = Workbook(sheets: [makeSheet("Data", id: 1, ["D1": "=" + source])])
            let reason = FormulaSupportReason.unpairedArguments(function: function, leading: leading, count: count)
            checkEqual(workbook.formulaIssues().first?.reasons, [reason], source)
            checkEqual(FormulaEvaluation.evaluate(source, in: workbook, sheet: 0), .value(.error(.value)), source)
            let address = CellAddress(a1: "D1")!
            let state = RecalcState(workbook: workbook, todaySerial: 1)
            let evaluator = Evaluator(context: RecalcContext(state: state, currentSheet: 0, currentCell: address))
            checkEqual(evaluator.scalar(try FormulaParser.parse(source)), .error(.value), "evaluator rejects an unpaired call")
            Recalculator.recalculate(&workbook)
            checkEqual(workbook.sheets[0].cells[address]?.value, .error(.value), "keeps the error value when there is no file cache")
        }
        let workbook = Workbook(sheets: [makeSheet("Data", id: 1, ["D1": "=IFS(FALSE,1,TRUE,2)",
            "D2": "=COUNTIFS(A1:A2,1)", "D3": "=SUMIFS(A1:A2,B1:B2,1)", "D4": "=AVERAGEIFS(A1:A2,B1:B2,1)"])])
        check(workbook.formulaIssues().isEmpty, "complete pairs work with and without a leading argument")
    }

    group("formula support: known array-returning calls are distinguished from runtime shape errors") {
        let sheet = makeSheet("Data", id: 1, [
            "H1": "=INDEX(A1:B3,0,2)", "H2": "=SUM(INDEX(A1:B3,2,-0))", "H3": "=INDEX(A1:A3,+0)",
            "H4": "=_xlfn.XLOOKUP(1,A1:A3,B1:C3)", "H5": "=XLOOKUP(1,A1:C1,A2:C3)",
            "H6": "=XLOOKUP(1,A1:A3,B1:C2)", "H7": "=XLOOKUP(1,A1:A3,B1:B3)",
            "H8": "=INDEX(A1:B3,E1,2)", "H9": "=INDEX(7,0)", "E1": "0",
        ])
        let workbook = Workbook(sheets: [sheet])
        let issues = workbook.formulaIssues()
        checkEqual(issues.map { $0.address.a1 }, ["H1", "H2", "H3", "H4", "H5"], "only statically known array returns")
        checkEqual(issues.map(\.reasons), [[.unsupportedArrayResult(function: "INDEX")], [.unsupportedArrayResult(function: "INDEX")],
            [.unsupportedArrayResult(function: "INDEX")], [.unsupportedArrayResult(function: "XLOOKUP")],
            [.unsupportedArrayResult(function: "XLOOKUP")]])
        checkEqual(FormulaEvaluation.evaluate("INDEX(7,0)", in: workbook, sheet: 0), .value(.number(7)), "scalar INDEX stays supported")
    }

    group("formula support: diagnostics leave outer calls and dependency recalculation intact") {
        let examples: [(String, CellValue)] = [
            ("IF(FALSE,INDEX(A1:A3,0),42)", .number(42)),
            ("IFERROR(INDEX(A1:A3,0),99)", .number(99)),
            ("ISERROR(INDEX(A1:A3,0))", .bool(true)),
            ("IFERROR(IFS(TRUE,1,FALSE),7)", .number(7)),
        ]
        var sheet = makeSheet("Data", id: 1, ["D1": "100"])
        for (row, example) in examples.enumerated() {
            sheet.cells[row, 1] = Cell(formula: CellFormula(source: example.0))
        }
        let dependent = CellAddress(a1: "B5")!
        sheet.cells[dependent] = Cell(value: .number(100), formula: CellFormula(
            source: "IF(FALSE,INDEX(A1:A3,0),D1)", cachedValue: .number(100)))
        var workbook = Workbook(sheets: [sheet])
        let cache = RecalcCache()
        let options = RecalcOptions(cache: cache)
        let report = Recalculator.recalculate(&workbook, options: options)
        checkEqual(report.calculated, 5)
        check(report.notRecalculated.isEmpty, "all outer calls enter the evaluator")
        let issues = workbook.formulaIssues(cache: cache)
        checkEqual(issues.count, 5, "preflight still finds the nested calls")
        checkEqual(issues.first { $0.address.a1 == "B4" }?.reasons,
                   [.unpairedArguments(function: "IFS", leading: 0, count: 3)])
        checkEqual(issues.first { $0.address == dependent }?.reasons, [.unsupportedArrayResult(function: "INDEX")])
        for (row, example) in examples.enumerated() {
            checkEqual(workbook.sheets[0].cells[row, 1]?.value, example.1, example.0)
            checkEqual(FormulaEvaluation.evaluate(example.0, in: workbook, sheet: 0), .value(example.1), example.0)
        }
        workbook.enter(.number(200, format: nil), at: CellAddress(a1: "D1")!, sheet: 0)
        Recalculator.recalculate(&workbook, options: options)
        checkEqual(workbook.sheets[0].cells[dependent]?.value, .number(200), "changing a dependency recalculates the result")
        checkEqual(workbook.sheets[0].cells[dependent]?.formula?.cachedValue, .number(100), "the original Excel cache is preserved")
        checkEqual(cache.planBuilds, 1, "editing the dependency value reuses the calculation plan")
    }

    group("formula support: checking a workbook neither updates nor seeds the recalc caches") {
        let cache = RecalcCache()
        let cold = FormulaParseCache.shared.entryCount
        var workbook = Workbook(sheets: [makeSheet("Data", id: 1, ["A1": "=UNREGISTERED_CHECK_COLD(1729)"])])
        checkEqual(workbook.formulaIssues(cache: cache).count, 1, "cold plan can still report pending formulas")
        checkEqual(workbook.formulaIssues().count, 1, "a check with no session cache is also read-only")
        checkEqual([cache.planBuilds, cache.fullScans, cache.rowsRescanned, FormulaParseCache.shared.entryCount], [0, 0, 0, cold])

        Recalculator.recalculate(&workbook, options: RecalcOptions(cache: cache))
        let before = [cache.planBuilds, cache.fullScans, cache.rowsRescanned, FormulaParseCache.shared.entryCount]
        checkEqual(workbook.formulaIssues(cache: cache).first?.reasons, [.function("UNREGISTERED_CHECK_COLD")], "existing plan hit")
        var edited = workbook
        edited.sheets[0].cells[0, 0]?.formula?.source = "UNREGISTERED_CHECK_MISS(1891)"
        checkEqual(edited.formulaIssues(cache: cache).first?.reasons, [.function("UNREGISTERED_CHECK_MISS")], "a miss sees the new source")
        checkEqual([cache.planBuilds, cache.fullScans, cache.rowsRescanned, FormulaParseCache.shared.entryCount], before,
                   "no counters or shared parser entries are added, on either a hit or a miss")
        Recalculator.recalculate(&workbook, options: RecalcOptions(cache: cache))
        checkEqual([cache.planBuilds, cache.fullScans, cache.rowsRescanned], Array(before.prefix(3)), "the previous cache entry is intact")
    }
}
