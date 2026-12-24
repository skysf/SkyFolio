import Foundation
@testable import SkySheetCore
@testable import SkySheetFiles

/// 表格引用（`Table1[Amount]`）和定义的名称：和 Excel 存的结果对照，再加上写法、改表头、复制删除这些自己造的。
@MainActor
func tableReferenceChecks() {
    group("table references: Excel's own results") {
        compareWithExcel("IronCalc/tables.xlsx", minimum: 196)
        compareWithExcel("IronCalc/tables_issue_1735.xlsx", minimum: 14)
    }

    group("table references: how they are written") {
        // 原文 → 规范写法（nil 是读不懂）。读得懂的都能原样读回来。
        let cases: [(String, String?)] = [
            ("Table1[Amount]", "Table1[Amount]"), ("Table1[ Amount ]", "Table1[Amount]"), ("Table1[]", "Table1[]"),
            ("Table1[#all]", "Table1[#All]"), ("Table1[[#Headers],[#Data],[A]:[C]]", "Table1[[#Headers],[#Data],[A]:[C]]"),
            ("Table1[[#Data], [#Headers]]", "Table1[[#Headers],[#Data]]"), ("Table1[@]", "Table1[#This Row]"),
            ("Table1[@Qty]", "Table1[[#This Row],[Qty]]"), ("[@[Unit Price]:[Qty]]", "[[#This Row],[Unit Price]:[Qty]]"),
            ("Table1[[total ]]", "Table1[[total ]]"), ("Table1['#Items]", "Table1['#Items]"),
            ("Table1[it''s '[x']]", "Table1[it''s '[x']]"), ("Table1[a, b: c]", "Table1[a, b: c]"),
            ("Table1[Amount", nil), ("Table1[[A][B]]", nil), ("Table1[#Nope]", nil), ("Table1[[A]:[B]:[C]]", nil),
            ("Table1[[#All],[#Totals]]", nil), ("Table1[a[b]]", nil),
        ]
        for (text, expected) in cases {
            guard case .structured(let reference)? = (try? FormulaLexer.tokenize(text))?.first?.kind else {
                check(expected == nil, "\(text) should be readable")
                continue
            }
            checkEqual(reference.text, expected, text)
            guard case .structured(let again)? = (try? FormulaLexer.tokenize(reference.text))?.first?.kind else {
                fail("\(reference.text) should read back")
                continue
            }
            checkEqual(again, reference, "\(text) reads back the same")
        }
    }

    group("table references: typing, outside the table and missing names") {
        var workbook = salesWorkbook()
        func value(_ a1: String, sheet: Int = 0) -> CellValue? { workbook.sheets[sheet].cells[CellAddress(a1: a1)!]?.value }
        workbook.enter(.formula("[@Qty]*Sales[@Price]"), at: CellAddress(a1: "C3")!, sheet: 0)
        workbook.enter(.formula("SUM(sales[QTY])"), at: CellAddress(a1: "A1")!, sheet: 1)
        workbook.enter(.formula("SUM(Sales[[Qty]:[Price]])"), at: CellAddress(a1: "A2")!, sheet: 1)
        workbook.enter(.formula("Sales[@Qty]"), at: CellAddress(a1: "A9")!, sheet: 1)
        workbook.enter(.formula("Sales[#Totals]"), at: CellAddress(a1: "A3")!, sheet: 1)
        workbook.enter(.formula("ROWS(Sales)"), at: CellAddress(a1: "A4")!, sheet: 1)
        workbook.enter(.formula("SUM(Sales[@Qty]:Sales[@Price])"), at: CellAddress(a1: "E3")!, sheet: 0)
        let report = Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday))
        checkEqual(workbook.sheets[0].cells[CellAddress(a1: "C3")!]?.formula?.source,
                   "Sales[[#This Row],[Qty]]*Sales[[#This Row],[Price]]", "shorthand is stored the way files need it")
        checkEqual(value("C3"), num("12"), "[@Qty]*[@Price]")
        checkEqual(value("A1", sheet: 1), num("6"), "from another sheet, names ignore case")
        checkEqual(value("A2", sheet: 1), num("18"), "a span of columns")
        checkEqual(value("A9", sheet: 1), .error(.value), "this row, outside the data rows")
        checkEqual(value("A3", sheet: 1), .error(.ref), "the table has no totals row")
        checkEqual(value("A4", sheet: 1), num("3"), "the bare name is the data rows")
        checkEqual(value("E3"), num("8"), "a range from one table cell to another")
        checkEqual(report.notRecalculated.count, 0, "nothing left out: \(report.notRecalculated)")
        for (formula, reason) in [("SUM(Sales[Tax])", "no column called Tax"), ("SUM(Nope[Qty])", "no table called Nope"),
                                  ("[@Qty]", "outside the table")] {
            guard case .unsupported(let message) = FormulaEvaluation.evaluate(formula, in: workbook, sheet: 1) else {
                fail("\(formula) should explain itself")
                continue
            }
            check(message.contains(reason), "\(formula): \(message)")
        }
        checkEqual(FormulaEvaluation.evaluate("SUM(Sales[Price])", in: workbook, sheet: 1), .value(num("12")), "evaluate reads tables")
    }

    group("defined names") {
        var workbook = salesWorkbook()
        workbook.definedNames = [
            DefinedName(name: "Rate", formula: "0.1"), DefinedName(name: "Quantities", formula: "Sales[Qty]"),
            DefinedName(name: "First", formula: "Data!$A$2"), DefinedName(name: "First", formula: "Data!$A$3", sheetIndex: 1),
            DefinedName(name: "Loop", formula: "Loop+1"), DefinedName(name: "Above", formula: "Data!A1"),
            DefinedName(name: "Taxed", formula: "SUM(Quantities)*Rate"),
        ]
        for (row, formula) in ["Taxed", "first*2", "SUM(Quantities)", "Loop", "Above"].enumerated() {
            workbook.sheets[1].cells[row, 0] = Cell(formula: CellFormula(source: formula, cachedValue: num("9")))
        }
        workbook.sheets[0].cells[8, 0] = Cell(formula: CellFormula(source: "First*2"))
        let cache = RecalcCache()
        let report = Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday, cache: cache))
        let values = (0..<5).map { workbook.sheets[1].cells[$0, 0]?.value }
        checkEqual(values[0], num("0.6"), "names inside names")
        checkEqual(values[1], num("4"), "a name scoped to this sheet wins")
        checkEqual(values[2], num("6"), "a name for a table column")
        checkEqual(values[3], num("9"), "a name that refers to itself keeps the file's value")
        checkEqual(values[4], num("9"), "so does one with a relative reference")
        checkEqual(workbook.sheets[0].cells[8, 0]?.value, num("2"), "elsewhere the workbook-wide name applies")
        check(report.notRecalculated[FormulaLocation(sheet: 1, address: CellAddress(row: 4, column: 0))]?.contains("relative") == true,
              "and says why")
        // 只改了名称的定义，公式原文没变：缓存的计划不能接着用。
        workbook.definedNames[0].formula = "0.5"
        Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday, cache: cache))
        checkEqual(workbook.sheets[1].cells[0, 0]?.value, num("3"), "changing a name replans")
        checkEqual(cache.planBuilds, 2, "once")
    }

    group("tables: renaming a header follows through") {
        let source = try XLSXReader.readDocument(Data(contentsOf: fixtureURL("IronCalc/tables.xlsx")))
        var workbook = source.workbook
        let cache = RecalcCache()
        Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday, cache: cache))
        let before = workbook
        let sheet = workbook.sheetIndex(named: "Escape")!
        func header(_ a1: String) -> CellValue? { workbook.sheets[sheet].cells[CellAddress(a1: a1)!]?.value }
        workbook.enter(.value(.text("Net '[a]\n#1")), at: CellAddress(a1: "B1")!, sheet: sheet)
        workbook.enter(.value(.text("column1")), at: CellAddress(a1: "C1")!, sheet: sheet)
        workbook.enter(.clear, at: CellAddress(a1: "D1")!, sheet: sheet)
        check(workbook.finishEditing(since: before, author: .user, cache: cache) == nil, "header edits are allowed")
        checkEqual(Array(workbook.sheets[sheet].tables[0].columns.prefix(4)), ["Column1", "Net '[a]\n#1", "column12", "Column4"],
                   "new names, made unique and never empty")
        checkEqual([header("C1"), header("D1")], [.text("column12"), .text("Column4")], "the header cells say the same")
        checkEqual(workbook.sheets[sheet].cells[CellAddress(a1: "C6")!]?.formula?.source, "SUBTOTAL(109,Table9[column12])", "formulas follow")
        for a1 in ["B6", "C6", "D6", "E6", "E2"] {
            let cell = CellAddress(a1: a1)!
            checkEqual(workbook.sheets[sheet].cells[cell]?.value, before.sheets[sheet].cells[cell]?.value, "\(a1) still adds up")
        }
        let (write, saved) = try save(workbook, source: source.source, baseline: before)
        checkEqual(saved.workbook.sheets[sheet].tables, workbook.sheets[sheet].tables, "saved and read back")
        let parts = try zipContents(write.data)
        let part = String(decoding: parts["xl/tables/table9.xml"] ?? Data(), as: UTF8.self)
        check(part.contains("name=\"Net '[a]_x000a_#1\""), "line breaks are written the way Excel does")
        check(part.contains("SUBTOTAL(109,Table9[[#This Row],[Net '''[a']\n'#1]:[Column4]])"), "the calculated column's formula too")
        check(part.contains("totalsRowFunction=\"min\""), "everything else in the part is untouched")
        let untouched = try zipContents(Data(contentsOf: fixtureURL("IronCalc/tables.xlsx")))
        checkEqual(parts["xl/tables/table1.xml"], untouched["xl/tables/table1.xml"], "other tables are unchanged")
    }

    group("tables: AI cannot rename a column that original sheets use") {
        var workbook = salesWorkbook()
        workbook.sheets[0].role = .ai(AIAuthorship(created: AIAuthorship.Mark(.ai(client: "Claude Code", model: nil), date: Date(timeIntervalSince1970: 0))))
        workbook.sheets[1].cells[0, 0] = Cell(formula: CellFormula(source: "SUM(Sales[Price])"))
        let before = workbook
        do {
            try workbook.editSparingOriginalFormulas { $0.enter(.value(.text("Cost")), at: CellAddress(a1: "B1")!, sheet: 0) }
            fail("renaming Price went through: \(workbook.sheets[1].cells[0, 0]?.formula?.source ?? "-")")
        } catch let error as OriginalFormulasWouldChange {
            checkEqual(error.cells, ["Out!A1"], "the original formula that would change")
        }
        check(workbook == before, "nothing changed")
        try workbook.editSparingOriginalFormulas { $0.enter(.value(.text("Remark")), at: CellAddress(a1: "C1")!, sheet: 0) }
        checkEqual(workbook.sheets[0].tables[0].columns, ["Qty", "Price", "Remark"], "a column nobody refers to can be renamed")
    }

    group("formulas: everything they read is calculated first") {
        // 每条都把被读的公式放在后面，第一次算完再改一格：漏了依赖的话显示的是上一遍的旧值。
        func recalculated(_ cells: [String: String], change a1: String, to value: String, read: String = "A1") -> [CellValue?] {
            var workbook = Workbook(sheets: [makeSheet("Sheet1", id: 1, cells)])
            let cache = RecalcCache()
            Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday, cache: cache))
            let first = workbook.sheets[0].cells[CellAddress(a1: read)!]?.value
            workbook.enter(.value(num(value)), at: CellAddress(a1: a1)!, sheet: 0)
            Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday, cache: cache))
            return [first, workbook.sheets[0].cells[CellAddress(a1: read)!]?.value]
        }
        for criteria in ["INDEX(B1:B2,0)", "INDEX(B1:B2,E1)", "INDEX(B1:B2,,1)", "INDEX(B1:B2,E1,1)", "INDEX(B1:B2,0,F1)"] {
            checkEqual(recalculated(["A1": "=SUMIF(\(criteria),1,C1:C2)", "B1": "1", "B2": "1", "C1": "10", "C2": "=D1", "D1": "20", "E1": "0", "F1": "1"],
                                    change: "D1", to: "50"), [num("30"), num("60")], "SUMIF(\(criteria),…)")
        }
        checkEqual(recalculated(["A1": "=SUMIF(INDEX(B1:B2,1),1,C1:C2)", "B1": "1", "B2": "1", "C1": "10", "C2": "=A1"], change: "C1", to: "50"),
                   [num("10"), num("50")], "one fixed cell still reads one cell")
        let nested = ["B1": "=SUBTOTAL(9,C1:C2)", "B2": "5", "C1": "10", "E1": "4"]
        for option in ["4", "E1", "6"] {
            checkEqual(recalculated(nested.merging(["A1": "=AGGREGATE(9,\(option),B1:B2)"]) { $1 }, change: "C1", to: "20"),
                       [num("15"), num("25")], "AGGREGATE option \(option) counts nested subtotals")
        }
        checkEqual(recalculated(nested.merging(["A1": "=AGGREGATE(9,0,B1:B2)"]) { $1 }, change: "C1", to: "20"), [num("5"), num("5")], "option 0 skips them")

        var workbook = Workbook(sheets: [makeSheet("Sheet1", id: 1, ["A1": "=LEN(Label)", "B1": "1"])])
        workbook.definedNames = [DefinedName(name: "Label", formula: "\"\u{E9}\"")]
        let cache = RecalcCache()
        Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday, cache: cache))
        checkEqual(workbook.sheets[0].cells[0, 0]?.value, num("1"), "one scalar")
        workbook.definedNames[0].formula = "\"e\u{301}\""
        Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday, cache: cache))
        checkEqual(workbook.sheets[0].cells[0, 0]?.value, num("2"), "the same letter spelled with two scalars replans")
    }

    group("tables: copying and deleting their sheet") {
        var workbook = salesWorkbook()
        workbook.sheets[0].cells[CellAddress(a1: "C2")!] = Cell(formula: CellFormula(source: "Sales[[#This Row],[Qty]]*2"))
        workbook.sheets[0].cells[CellAddress(a1: "D2")!] = Cell(formula: CellFormula(source: "SUM(Sales[Price])+ROWS(Sales)"))
        workbook.sheets[1].cells[0, 0] = Cell(formula: CellFormula(source: "SUM(Sales[Qty])+SUM(Data!A2)"))
        let copy = try workbook.copySheet(0)
        checkEqual(workbook.sheets[copy].tables, [], "the copy has no table")
        checkEqual(workbook.sheets[copy].cells[CellAddress(a1: "C2")!]?.formula?.source, "$A2*2", "this row becomes its own cell")
        checkEqual(workbook.sheets[copy].cells[CellAddress(a1: "D2")!]?.formula?.source, "SUM($B$2:$B$4)+ROWS($A$2:$C$4)",
                   "columns and the bare name become ranges")
        try workbook.deleteSheet(0)
        checkEqual(workbook.sheets[1].cells[0, 0]?.formula?.source, "SUM(#REF!)+SUM(#REF!)", "references to a deleted table")
    }
}

/// Data：表格 Sales 占 A1:C4（Qty、Price、Note，三行数据），另有一张空的 Out。
private func salesWorkbook() -> Workbook {
    var data = makeSheet("Data", id: 1, ["A1": "Qty", "B1": "Price", "C1": "Note", "A2": "1", "B2": "2", "A3": "2", "B3": "6",
                                         "A4": "3", "B4": "4"])
    data.tables = [SheetTable(id: 1, name: "Sales", range: CellRange(a1: "A1:C4")!, columns: ["Qty", "Price", "Note"])]
    return Workbook(sheets: [data, Sheet(id: 2, name: "Out")])
}

/// 整本重算，凡是算得了的公式都和文件里 Excel 存的结果比。`minimum`：至少要比到这么多条，免得悄悄少比。
@MainActor
func compareWithExcel(_ fixture: String, minimum: Int, tolerance: Double = 1e-12) {
    let original: Workbook
    do { original = try XLSXReader.read(contentsOf: fixtureURL(fixture)) } catch { return fail("\(fixture): \(error)") }
    var workbook = original
    let report = Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday))
    var compared = 0
    var reasons: [String: Int] = [:]
    func compare(_ value: CellValue, _ expected: CellValue, _ place: String) {
        if case .number(let expected) = expected, case .number(let actual) = value {
            let error = DecimalMath.double(abs(actual - expected)) / max(abs(DecimalMath.double(expected)), 1e-300)
            check(error <= tolerance || actual == expected, "\(place): got \(actual), Excel \(expected)")
        } else if case .error(let error) = value {
            // #SPILL!、#CALC! 在文件里写成 #VALUE!。
            check(.error(FormulaElements.storable(error)) == expected, "\(place): got \(value), Excel \(expected)")
        } else {
            check(value == expected, "\(place): got \(value), Excel \(expected)")
        }
    }
    for (index, sheet) in workbook.sheets.enumerated() {
        let before = original.sheets[index]
        sheet.cells.forEach { address, cell in
            guard let formula = cell.formula else { return }
            if let reason = report.notRecalculated[FormulaLocation(sheet: index, address: address)] {
                reasons[reason, default: 0] += 1
                return
            }
            guard let cached = formula.cachedValue, !formula.source.contains("RAND") else { return }
            compared += 1
            let place = "\(fixture) \(sheet.name)!\(address.a1) =\(formula.source)"
            compare(cell.value, cached, place)
            // 铺到的每一格也比，大小要一样。
            checkEqual(sheet.spills[address], before.spills[address], "\(place): the cells it fills")
            guard let range = before.spills[address] else { return }
            for row in range.start.row...range.end.row {
                for column in range.start.column...range.end.column where CellAddress(row: row, column: column) != address {
                    let cell = CellAddress(row: row, column: column)
                    compare(sheet.cells[cell]?.value ?? .empty, before.cells[cell]?.value ?? .empty, "\(place), \(cell.a1)")
                }
            }
        }
    }
    check(compared >= minimum, "\(fixture): compared \(compared) formulas, expected at least \(minimum)")
    print("\(fixture): \(compared) formulas compared with Excel; not calculated: \(reasons.sorted { $0.value > $1.value }.map { "\($0.value)× \($0.key)" })")
}

/// 把文件夹里每一份工作簿重算一遍，和 Excel 存的结果比，只打印，不算通过没通过。
@MainActor
func compareFolderWithExcel(_ folder: URL) {
    let files = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
        .filter { $0.pathExtension == "xlsx" }.sorted { $0.path < $1.path }
    let volatile = ["RAND(", "RANDBETWEEN(", "RANDARRAY(", "NOW(", "TODAY("]
    var compared = 0, wrong = 0
    var missing: [String: Int] = [:]
    for file in files {
        guard let original = try? XLSXReader.read(contentsOf: file) else {
            print("读不了 \(file.lastPathComponent)")
            continue
        }
        var workbook = original
        let report = Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday))
        var problems: [String] = []
        for (index, sheet) in workbook.sheets.enumerated() {
            sheet.cells.forEach { address, cell in
                guard let formula = cell.formula, let cached = formula.cachedValue else { return }
                if let reason = report.notRecalculated[FormulaLocation(sheet: index, address: address)] {
                    missing[reason, default: 0] += 1
                    return
                }
                guard !volatile.contains(where: { formula.source.uppercased().contains($0) }) else { return }
                compared += 1
                var same = cell.value == cached
                if case .number(let a) = cell.value, case .number(let b) = cached {
                    let x = DecimalMath.double(a), y = DecimalMath.double(b)
                    same = a == b || abs(x - y) <= 1e-9 * max(abs(x), abs(y), 1e-6)
                } else if case .error(let error) = cell.value { same = .error(FormulaElements.storable(error)) == cached }
                if same, sheet.spills[address] != original.sheets[index].spills[address] { same = false }
                guard !same else { return }
                wrong += 1
                problems.append("    \(sheet.name)!\(address.a1) =\(formula.source.prefix(110)) → \(cell.value), Excel \(cached)"
                    + (sheet.spills[address] != original.sheets[index].spills[address]
                        ? " 铺到 \(sheet.spills[address]?.a1 ?? "一格")，Excel \(original.sheets[index].spills[address]?.a1 ?? "一格")" : ""))
            }
        }
        if !problems.isEmpty { print("\(file.lastPathComponent)：\(problems.count) 条不一样\n" + problems.prefix(6).joined(separator: "\n")) }
    }
    print("一共 \(files.count) 份，比了 \(compared) 条，\(wrong) 条不一样")
    print("算不了的：" + missing.sorted { $0.value > $1.value }.prefix(60).map { "\($0.value)× \($0.key)" }.joined(separator: "；"))
}
