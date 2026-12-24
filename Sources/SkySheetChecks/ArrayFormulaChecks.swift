import Foundation
@testable import SkySheetCore
@testable import SkySheetFiles

/// 数组公式：FILTER、SORT、UNIQUE 这些结果铺到多格的，和逐格算的老式数组公式。
@MainActor
func arrayFormulaChecks() {
    group("array formulas: Excel's own results") {
        compareWithExcel("IronCalc/arrays/SORT.xlsx", minimum: 16)
        compareWithExcel("IronCalc/arrays/FILTER_ERRORS.xlsx", minimum: 5)
        compareWithExcel("IronCalc/arrays/spill_operator.xlsx", minimum: 10)
        compareWithExcel("IronCalc/arrays/overview.xlsx", minimum: 5)
        compareWithExcel("IronCalc/arrays/legacy_and_dynamic.xlsx", minimum: 11)
    }

    group("array formulas: typing one, blocking it, and clearing the way") {
        var book = ArrayBook(["A1": "Item", "B1": "Qty", "A2": "Pen", "B2": "5", "A3": "Ink", "B3": "12", "A4": "Pad", "B4": "9"])
        book.type("FILTER(A2:B4,B2:B4>8)", "D2")
        checkEqual(book.text("D2:E4"), ["Ink|12", "Pad|9", "|"], "fills two rows of two columns")
        check(book["D2"]?.formula?.isDynamicArray == true && book["E3"]?.isSpilled == true && book["E3"]?.formula == nil, "one formula, plain results")
        book.type("SUM(E:E)", "G1")
        book.type("COUNT(D2#)", "G2")
        checkEqual([book.value("G1"), book.value("G2")], [num("21"), num("2")], "other formulas read the results")
        book.type("20", "B2")
        checkEqual(book.text("D2:E4"), ["Pen|20", "Ink|12", "Pad|9"], "grows with the data")
        checkEqual([book.value("G1"), book.value("G2")], [num("41"), num("3")], "and so does what reads it")
        book.type("note", "E3")
        checkEqual(book.value("D2"), .error(.other("#SPILL!")), "something is in the way")
        checkEqual(book.text("D3:E4"), ["|note", "|"], "nothing else is left behind")
        book.clear("E3")
        checkEqual(book.text("D2:E4"), ["Pen|20", "Ink|12", "Pad|9"], "clearing it fills again")
        book.clear("D3:E3")
        checkEqual(book.text("D2:E4"), ["Pen|20", "Ink|12", "Pad|9"], "results cannot be deleted one by one")
        book.type("1", "B3")
        book.type("1", "B4")
        checkEqual(book.text("D2:E4"), ["Pen|20", "|", "|"], "shrinks without leftovers")
        book.type("0", "B2")
        checkEqual(book.value("D2"), .error(.other("#CALC!")), "no matches")
        book.clear("D2")
        checkEqual(book.workbook.sheets[0].spills, [:], "deleting the formula takes its results along")
    }

    group("array formulas: which typed formulas fill cells") {
        let cells = ["A1": "3", "A2": "1", "A3": "2", "B1": "x", "B2": "y", "B3": "x"]
        let cases: [(String, String)] = [
            ("A1:A3*2", "6;2;4"), ("A1:A3", "3;1;2"), ("SORT(A1:A3,,-1)", "3;2;1"), ("UNIQUE(B1:B3)", "x;y"), ("SEQUENCE(2,2,10,5)", "10,15;20,25"),
            ("TRANSPOSE(A1:B2)", "3,1;x,y"), ("{1,2;3,4}*10", "10,20;30,40"), ("IF(A1:A3>1,B1:B3,\"-\")", "x;-;x"), ("LEN({\"a\",\"bb\"})", "1,2"),
            ("SORTBY(B1:B3,A1:A3)", "y;x;x"), ("INDEX(A1:B3,2,0)", "1,y"), ("XLOOKUP(1,A1:A3,A1:B3)", "1,y"), ("VSTACK(A1:A2,9)", "3;1;9"),
            ("HSTACK(A1:A2,B1:B2)", "3,x;1,y"), ("TAKE(A1:A3,-2)", "1;2"), ("DROP(A1:A3,1)", "1;2"), ("CHOOSECOLS(A1:B2,2,1)", "x,3;y,1"),
            ("TOROW(A1:B2)", "3,x,1,y"), ("WRAPROWS(SEQUENCE(4),2)", "1,2;3,4"), ("TEXTSPLIT(\"a,b;c,d\",\",\",\";\")", "a,b;c,d"),
            ("ROW(A1:A3)*10", "10;20;30"), ("COUNTIF(B1:B3,UNIQUE(B1:B3))", "2;1"), ("LET(n,A1:A3,big,n>1,FILTER(n,big))", "3;2"),
            ("SUM(A1:A3*2)", "12"), ("SUM(FILTER(A1:A3,B1:B3=\"x\"))", "5"), ("SUMPRODUCT((B1:B3=\"x\")*A1:A3)", "5"), ("@A1:A3", "3"),
            ("MATCH(1,INDEX((B1:B3=\"x\")*(A1:A3=2),0),0)", "3"), ("LET(a,2,b,a*3,a+b)", "8"), ("VLOOKUP(\"y\",CHOOSE({1,2},B1:B3,A1:A3),2,FALSE)", "1"),
            ("SUM(A1:INDEX(A1:A3,2))", "4"), ("SUM(OFFSET(A1,1,0,2))", "3"), ("SUM(INDIRECT(\"A1:A\"&2))", "4"), ("LOOKUP(2,1/(B1:B3=\"x\"),A1:A3)", "2"),
        ]
        for (formula, expected) in cases {
            var book = ArrayBook(cells)
            book.type(formula, "D1")
            let range = book.workbook.sheets[0].spills[CellAddress(a1: "D1")!] ?? CellRange(a1: "D1")!
            let shown = book.text(range.a1).map { $0.replacingOccurrences(of: "|", with: ",") }.joined(separator: ";")
            checkEqual(shown, expected, "=\(formula)")
        }
        // 普通公式照旧是普通公式：文件里不多写一个数组标记。
        for formula in ["SUM(A1:A3)", "SUMPRODUCT((B1:B3=\"x\")*A1:A3)", "INDEX(A1:A3,2)", "XLOOKUP(1,A1:A3,B1:B3)", "VLOOKUP(3,A1:B3,2,0)",
                        "SUM({1,2,3})", "COUNTIF(B1:B3,\"x\")", "IF(A1>1,A2,A3)", "MATCH(1,{3,1},0)", "@A1:A3"] {
            var book = ArrayBook(cells)
            book.type(formula, "D1")
            checkEqual(book["D1"]?.formula?.isDynamicArray, false, "=\(formula) is an ordinary formula")
        }
        checkEqual(FormulaEvaluation.evaluate("A1:A3*2", in: ArrayBook(cells).workbook, sheet: 0),
                   .array(Grid(rows: 3, columns: 1, values: [num("6"), num("2"), num("4")])), "evaluating without writing gives the whole array")
    }

    group("array formulas: formulas from older files keep implicit intersection") {
        var workbook = Workbook(sheets: [makeSheet("Sheet1", id: 1, ["A1": "3", "A2": "1", "A3": "2", "C2": "=A1:A3*2", "D9": "=A1:A3"])])
        Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday))
        checkEqual(workbook.sheets[0].cells[CellAddress(a1: "C2")!]?.value, num("2"), "the cell in the same row")
        checkEqual(workbook.sheets[0].cells[CellAddress(a1: "D9")!]?.value, .error(.value), "nothing in the same row")
        checkEqual(workbook.sheets[0].spills, [:], "nothing fills")
    }

    group("array formulas: a chain settles, and only then") {
        var book = ArrayBook(["A1": "1", "A2": "2", "A3": "3"])
        book.type("SUM(D:D)", "F1")
        book.type("SORT(C1#,,-1)", "D1")   // 读到还没有的数组：先是错误
        checkEqual(book.value("F1"), .error(.ref), "nothing to read yet")
        book.type("FILTER(A1:A5,A1:A5>1)", "C1")
        checkEqual(book.text("C1:D2"), ["2|3", "3|2"], "one array feeds the next")
        checkEqual(book.value("F1"), num("5"), "and the total")
        book.type("7", "A4")
        checkEqual(book.text("C1:D3"), ["2|7", "3|3", "7|2"], "all of them follow an edit")
        checkEqual(book.value("F1"), num("12"), "the total too")
        let builds = book.cache.planBuilds
        book.type("8", "A4")
        checkEqual(book.cache.planBuilds, builds, "same size, same plan")
    }

    group("array formulas: rows, copies and fills") {
        var book = ArrayBook(["A1": "1", "A2": "2", "A3": "3"])
        book.type("A1:A3*10", "C1")
        try book.workbook.insert(1, .rows, at: 1, sheet: 0)
        book.recalculate()
        checkEqual(book["C1"]?.formula?.source, "A1:A4*10", "the reference grew")
        checkEqual(book.text("C1:C5"), ["10", "0", "20", "30", ""], "and the results were laid out again")
        let copy = try book.workbook.copySheet(0)
        book.recalculate()
        checkEqual(book.workbook.sheets[copy].spills, [CellAddress(a1: "C1")!: CellRange(a1: "C1:C4")!], "a copied sheet has its own array")
        var fill = ArrayBook(["A1": "1", "B1": "2", "A2": "3", "B2": "4", "A3": "5", "B3": "6"])
        fill.type("A1:B1*10", "D1")
        fill.workbook.fillDown(row: 0, columns: 3...3, through: 2, sheet: 0)
        fill.recalculate()
        checkEqual(fill.text("D1:E3"), ["10|20", "30|40", "50|60"], "each copy fills from its own cell")
    }

    group("array formulas: formulas that find their cells while calculating") {
        var book = ArrayBook(["C1": "1"])
        book.type("INDIRECT(\"B2\")", "A1")
        book.type("SEQUENCE(2,1,1,C1)", "B1")
        checkEqual(book.value("A1"), num("2"), "INDIRECT comes first in the sheet and still reads what the array filled")
        book.type("10", "C1")
        checkEqual(book.value("A1"), num("11"), "and follows it when only the filled cells change")
        book.type("SUM(OFFSET(B1,0,0,3))", "A2")
        book.type("3", "D1")
        book.type("SEQUENCE(D1)", "B1")
        checkEqual(book.value("A2"), num("6"), "OFFSET sees the new size")
        book.type("1", "D1")
        checkEqual([book.value("A1"), book.value("A2")], [num("0"), num("1")], "and nothing is left when it shrinks")
    }

    group("array formulas: replacing one that filled cells") {
        var book = ArrayBook([:])
        book.type("SUM(A2:A3)", "C1")
        for next in ["NOSUCHFUNC()", "1+", "INDEX()", "INDEX(B1:B3)", "XLOOKUP(1)"] {
            book.type("SEQUENCE(3)", "A1")
            checkEqual(book.value("C1"), num("5"), "filled")
            book.type(next, "A1")
            checkEqual(book.text("A2:A3") + book.text("C1:C1"), ["", "", "0"], "=\(next) leaves nothing behind")
            _ = try save(book.workbook, source: nil, baseline: nil)
        }
        book.type("CHOOSEROWS(SEQUENCE(1,16384),SEQUENCE(100000,1,1,0))", "A1")
        checkEqual(book.value("A1"), .error(.num), "a result far bigger than its input is refused before it takes any memory")
        book.type("CHOOSECOLS(SEQUENCE(16384),SEQUENCE(1,16000,1,0))", "A1")
        checkEqual(book.value("A1"), .error(.num), "sideways too")
    }

    group("array formulas: what @ and # reach") {
        var book = ArrayBook(["A1": "10", "A2": "20", "A3": "30", "D1": "3"])
        book.type("@A1:INDEX(A1:A3,D1)", "B2")
        checkEqual(book.value("B2"), num("20"), "@ takes the whole range")
        book.type("SEQUENCE(2)", "F1")
        book.type("SUM(A1:F1#)", "G1")
        let forms = [("@A1:INDEX(A1:A3,D1)", "_xlfn.SINGLE(A1:INDEX(A1:A3,D1))"), ("SUM(A1:F1#)", "SUM(A1:_xlfn.ANCHORARRAY(F1))"),
                     ("@F1#", "_xlfn.SINGLE(_xlfn.ANCHORARRAY(F1))"), ("SUM(F1#:A3)", "SUM(_xlfn.ANCHORARRAY(F1):A3)"),
                     ("-@A1:A3+1", "-_xlfn.SINGLE(A1:A3)+1")]
        for (shown, stored) in forms {
            checkEqual(FormulaRewriter.storageForm(shown), stored, "\(shown) in a file")
            checkEqual(FormulaRewriter.displayForm(stored), shown, "and back")
            check(FormulaRewriter.meanTheSame(shown, stored), "\(shown) keeps its meaning")
        }
        check(!FormulaRewriter.meanTheSame("@A1:INDEX(A1:A3,D1)", "_xlfn.SINGLE(A1):INDEX(A1:A3,D1)"), "a reworded formula that means something else is noticed")
        let saved = try save(book.workbook, source: nil, baseline: nil).1
        var reopened = saved.workbook
        Recalculator.recalculate(&reopened, options: RecalcOptions(today: checkToday))
        checkEqual(reopened.sheets[0].cells[CellAddress(a1: "B2")!]?.value, num("20"), "the same after saving")
    }

    group("array formulas: files that break the rules") {
        func fixed(_ cells: [String: Cell], _ spills: [String: String]) -> Workbook {
            var sheet = Sheet(id: 1, name: "Sheet1")
            for (name, cell) in cells { sheet.cells[CellAddress(a1: name)!] = cell }
            for (name, range) in spills { sheet.spills[CellAddress(a1: name)!] = CellRange(a1: range)! }
            return Workbook(sheets: [sheet])
        }
        func array(_ source: String, _ range: String, _ value: String) -> Cell {
            var formula = CellFormula(source: source, arrayRange: CellRange(a1: range)!)
            formula.cachedValue = num(value)
            return Cell(value: num(value), formula: formula)
        }
        var overlapping = fixed(["A1": array("1", "A1:B1", "1"), "B1": Cell(value: num("7"), formula: CellFormula(source: "3+4"))], ["A1": "A1:B1"])
        let report = Recalculator.recalculate(&overlapping, options: RecalcOptions(today: checkToday))
        checkEqual(overlapping.sheets[0].cells[CellAddress(a1: "B1")!]?.formula?.source, "3+4", "a formula inside the array's cells survives")
        checkEqual(report.notRecalculated.count, 1, "and the array is reported as not calculated")
        var huge = fixed(["A1": array("1", "A1:XFD1048576", "1")], ["A1": "A1:XFD1048576"])
        Recalculator.recalculate(&huge, options: RecalcOptions(today: checkToday))
        checkEqual(huge.sheets[0].cells.count, 1, "a range as big as the sheet is not filled")
        var crossing = fixed(["A2": array("5", "A2:C2", "5"), "B1": array("6", "B1:B3", "6")], ["A2": "A2:C2", "B1": "B1:B3"])
        checkEqual(Recalculator.recalculate(&crossing, options: RecalcOptions(today: checkToday)).notRecalculated.count, 1, "two arrays cannot fill the same cell")

        // 算不了的动态数组：文件里的结果是唯一的一份，插行时跟着挪，不能先收掉。
        var cell = array("NOSUCHFUNC(1)", "A1:A3", "1")
        cell.formula?.isDynamicArray = true
        var spilled = Cell(value: num("2")); spilled.isSpilled = true
        var unknown = fixed(["A1": cell, "A2": spilled, "A3": spilled], ["A1": "A1:A3"])
        Recalculator.recalculate(&unknown, options: RecalcOptions(today: checkToday))
        try unknown.insert(1, .rows, at: 5, sheet: 0)
        try unknown.insert(1, .rows, at: 0, sheet: 0)
        Recalculator.recalculate(&unknown, options: RecalcOptions(today: checkToday))
        checkEqual(unknown.sheets[0].spills, [CellAddress(a1: "A2")!: CellRange(a1: "A2:A4")!], "it moves as one block")
        checkEqual(unknown.sheets[0].cells[CellAddress(a1: "A4")!]?.value, num("2"), "with the results from the file")
        do throws(StructureEditError) {
            try unknown.insert(1, .rows, at: 2, sheet: 0)
            check(false, "and cannot be cut in two")
        } catch { checkEqual(error, .splitsArrayFormula(CellRange(a1: "A2:A4")!), "and cannot be cut in two") }
    }

    group("array formulas: older arrays are changed as a whole") {
        let before = try XLSXReader.readDocument(Data(contentsOf: fixtureURL("IronCalc/arrays/legacy_and_dynamic.xlsx"))).workbook
        var found = false
        for (index, sheet) in before.sheets.enumerated() {
            for (anchor, range) in sheet.spills where sheet.cells[anchor]?.formula?.isDynamicArray == false {
                found = true
                var part = before
                part.enter(.value(.text("mine")), at: range.end, sheet: index)
                checkEqual(part.lockedFormulaChange(since: before)?.reason, .arrayFormula(range), "typing inside \(range.a1)")
                var whole = before
                whole.clearContents(range, sheet: index)
                checkEqual(whole.lockedFormulaChange(since: before), nil, "clearing all of it")
            }
        }
        check(found, "the sample has an older array")
    }

    group("array formulas: error codes from the file") {
        var sheet = Sheet(id: 1, name: "Sheet1")
        sheet.cells[CellAddress(a1: "A1")!] = Cell(value: .error(.other("#GETTING_DATA")))
        sheet.cells[CellAddress(a1: "B1")!] = Cell(value: .empty, formula: CellFormula(source: "A1"))
        var workbook = Workbook(sheets: [sheet])
        Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday))
        let xml = String(decoding: try zipContents(save(workbook, source: nil, baseline: nil).0.data)["xl/worksheets/sheet1.xml"] ?? Data(), as: UTF8.self)
        checkEqual(xml.components(separatedBy: "#GETTING_DATA").count - 1, 2, "a code SkyFolio does not know is written as it was")
    }

    group("array formulas: saving") {
        var book = ArrayBook(["A1": "b", "A2": "a", "A3": "c"])
        book.type("SORT(A1:A3)", "C1")
        book.type("LET(x,C1#,CONCAT(x))", "E1")
        book.type("SUM(LEN(@A1:A3))", "F1")
        book.type("FILTER(A1:A3,A1:A3=\"z\")", "G1")
        let (write, saved) = try save(book.workbook, source: nil, baseline: nil)
        let files = try zipContents(write.data)
        let sheet = String(decoding: files["xl/worksheets/sheet1.xml"] ?? Data(), as: UTF8.self)
        check(sheet.contains("<c r=\"C1\" cm=\"1\" t=\"str\"><f t=\"array\" ref=\"C1:C3\">_xlfn._xlws.SORT(A1:A3)</f><v>a</v></c>"), "the way Excel stores it: \(sheet)")
        check(sheet.contains("<c r=\"C2\" t=\"str\"><v>b</v></c>"), "results are plain values")
        check(sheet.contains("_xlfn.LET(_xlpm.x,_xlfn.ANCHORARRAY(C1),_xlfn.CONCAT(_xlpm.x))"), "LET names and # have their own spelling in files")
        check(sheet.contains("<f>SUM(LEN(_xlfn.SINGLE(A1:A3)))</f>"), "so does @")
        check(sheet.contains("<c r=\"G1\" cm=\"1\" t=\"e\">") && sheet.contains("<v>#VALUE!</v>"), "#CALC! is stored as #VALUE!")
        check(files["xl/metadata.xml"] != nil, "with the metadata that makes it dynamic")
        checkEqual(saved.workbook.sheets[0].spills, book.workbook.sheets[0].spills, "read back as one array")
        checkEqual(CellInput.editingText(saved.workbook.sheets[0].cells[CellAddress(a1: "E1")!]!, styles: StyleTable(), dateSystem: .from1900),
                   "=LET(x,C1#,CONCAT(x))", "and shown the way it was typed")

        // 在 Excel 存的文件上改：原来就有的元数据接着用；没改的部件一个字节不动。
        let source = try XLSXReader.readDocument(Data(contentsOf: fixtureURL("IronCalc/arrays/SORT.xlsx")))
        var edited = source.workbook
        Recalculator.recalculate(&edited, options: RecalcOptions(today: checkToday))
        let before = edited
        edited.enter(.formula("UNIQUE(A2:A9)"), at: CellAddress(a1: "H2")!, sheet: 2)
        Recalculator.recalculate(&edited, options: RecalcOptions(today: checkToday))
        let (again, reread) = try save(edited, source: source.source, baseline: before)
        check(again.copiedEntries.contains("xl/metadata.xml"), "the file's own metadata is reused")
        checkEqual(reread.workbook.sheets[2].spills.count, 2, "both arrays are there")
    }

    group("array formulas: adding dynamic arrays to a file with other metadata") {
        let existing = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <metadata xmlns="\(mainNamespace)"><metadataTypes count="1"><metadataType name="XLRICHVALUE" cellMeta="1"/></metadataTypes>\
            <futureMetadata name="XLRICHVALUE" count="1"><bk><extLst/></bk></futureMetadata>\
            <cellMetadata count="1"><bk><rc t="1" v="0"/></bk></cellMetadata><valueMetadata count="1"><bk><rc t="1" v="0"/></bk></valueMetadata></metadata>
            """
        checkEqual(MetadataPart.dynamicArrays(in: Data(existing.utf8), part: "xl/metadata.xml"), [], "no dynamic arrays yet")
        guard let patched = MetadataWriter.appending(to: Data(existing.utf8)) else { return fail("could not add to it") }
        checkEqual(patched.index, 2, "added after what was there")
        checkEqual(MetadataPart.dynamicArrays(in: patched.data, part: "xl/metadata.xml"), [2], "and found again")
        let text = String(decoding: patched.data, as: UTF8.self)
        check(text.contains("<bk><rc t=\"1\" v=\"0\"/></bk><bk><rc t=\"2\" v=\"0\"/></bk>"), "existing numbers keep their meaning")
        check(text.contains("<valueMetadata count=\"1\"><bk><rc t=\"1\" v=\"0\"/></bk></valueMetadata>"), "everything else is untouched")
    }

    group("formula spelling: screen and file") {
        let cases = [("FILTER(A1:A9,A1:A9>1)", "_xlfn._xlws.FILTER(A1:A9,A1:A9>1)"), ("SUM(D2#)", "SUM(_xlfn.ANCHORARRAY(D2))"),
                     ("@Sheet2!A1:A3+1", "_xlfn.SINGLE(Sheet2!A1:A3)+1"), ("@INDEX(A1:A3,0)&\"@x#\"", "_xlfn.SINGLE(INDEX(A1:A3,0))&\"@x#\""),
                     ("LET(rate,0.1,LET(n,2,rate*n))", "_xlfn.LET(_xlpm.rate,0.1,_xlfn.LET(_xlpm.n,2,_xlpm.rate*_xlpm.n))"),
                     ("STDEV.S(A1:A9)", "_xlfn.STDEV.S(A1:A9)"), ("SUM(A1:A9)", "SUM(A1:A9)")]
        for (screen, file) in cases {
            checkEqual(FormulaRewriter.storageForm("=" + screen), file, screen)
            checkEqual(FormulaRewriter.displayForm(file), screen, file)
            checkEqual(FormulaRewriter.storageForm(file), file, "\(file) stays")
        }
        checkEqual(FormulaRewriter.displayForm("_xlfn.WEBSERVICE(A1)"), "_xlfn.WEBSERVICE(A1)", "unknown functions keep their prefix")
    }
}

/// 一张表，像用户那样输入、清空，每次都重算。
@MainActor
private struct ArrayBook {
    var workbook: Workbook
    let cache = RecalcCache()

    init(_ cells: [String: String]) {
        workbook = Workbook(sheets: [makeSheet("Sheet1", id: 1, cells)])
        recalculate()
    }

    subscript(a1: String) -> Cell? { workbook.sheets[0].cells[CellAddress(a1: a1)!] }
    func value(_ a1: String) -> CellValue? { self[a1]?.value }

    mutating func type(_ text: String, _ a1: String) {
        let isInput = DecimalMath.parse(text) != nil || text.allSatisfy(\.isLowercase)
        workbook.enter(isInput ? CellInput.parse(text) : .formula(text), at: CellAddress(a1: a1)!, sheet: 0)
        recalculate()
    }

    mutating func clear(_ a1: String) {
        workbook.clearContents(CellRange(a1: a1)!, sheet: 0)
        recalculate()
    }

    mutating func recalculate() { Recalculator.recalculate(&workbook, options: RecalcOptions(today: checkToday, cache: cache)) }

    /// 每行一条，格子用 | 隔开。
    func text(_ a1: String) -> [String] {
        let range = CellRange(a1: a1)!
        return (range.start.row...range.end.row).map { row in
            (range.start.column...range.end.column).map { column in
                ValueFormatter.format(workbook.sheets[0].cells[row, column]?.value ?? .empty, code: "General").text
            }.joined(separator: "|")
        }
    }
}
