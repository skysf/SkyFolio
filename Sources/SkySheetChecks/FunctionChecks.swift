import Foundation
@testable import SkySheetCore
import SkySheetFiles

/// 第一版的函数（设计 5.3 节）：数学、统计、条件、逻辑、查找、日期、文字。财务函数在 FinancialChecks.swift。
@MainActor
func functionChecks() {
    group("functions: every listed function is registered") {
        // 样例表和贷款计算一直在用的这些，一个都不能少；给 AI 的目录按字母排、不重复，界面上的 # 和 @ 不列进去。
        let essential = ["ABS", "AND", "AVERAGE", "AVERAGEIF", "AVERAGEIFS", "COLUMN", "COLUMNS", "CONCAT", "CONCATENATE",
                        "COUNT", "COUNTA", "COUNTIF", "COUNTIFS", "CUMIPMT", "CUMPRINC", "DATE", "DATEDIF", "DAY", "DAYS",
                        "EDATE", "EFFECT", "EOMONTH", "FILTER", "FIND", "FV", "HLOOKUP", "IF", "IFERROR", "IFNA", "IFS", "INDEX", "INT",
                        "IPMT", "IRR", "ISBLANK", "ISERR", "ISERROR", "ISLOGICAL", "ISNA", "ISNONTEXT", "ISNUMBER", "ISTEXT", "LEFT",
                        "LEN", "MATCH", "MAX", "MEDIAN", "MID", "MIN", "MOD", "MONTH", "NOMINAL", "NOT", "NPER", "NPV", "OR", "PMT",
                        "POWER", "PPMT", "PRODUCT", "PV", "RANK", "RANK.EQ", "RATE", "RIGHT", "ROUND", "ROUNDDOWN",
                        "ROUNDUP", "ROW", "ROWS", "SORT", "SQRT", "SUBSTITUTE", "SUBTOTAL", "SUM", "SUMIF", "SUMIFS", "SUMPRODUCT",
                        "SWITCH", "TEXT", "TODAY", "TRIM", "UNIQUE", "VLOOKUP", "WEEKDAY", "XIRR", "XLOOKUP", "XNPV", "YEAR"]
        checkEqual(essential.filter { !FunctionLibrary.names.contains($0) }, [], "nothing missing")
        checkEqual(FunctionLibrary.names, Array(Set(FunctionLibrary.names)).sorted(), "sorted, listed once")
        check(!FunctionLibrary.names.contains("ANCHORARRAY") && FunctionLibrary.spec(named: "ANCHORARRAY") != nil, "operators stay out of the list")
        for name in FunctionLibrary.names where name.contains(".") || FormulaRewriter.storagePrefixes[name] != nil {
            check(["ERROR.TYPE"].contains(name) || FormulaRewriter.storagePrefixes[name] != nil, "\(name) needs a prefix in files")
        }
    }

    group("functions: information tests keep original types") {
        let cells = ["A1": "50", "A2": "'50", "A3": "TRUE", "A4": "=1/0", "A5": "=#N/A", "A6": "=\"\""]
        checkValue("ISNUMBER(A1)", cells, .bool(true))
        for ref in ["A2", "A3", "A4", "A7", "\"50\""] { checkValue("ISNUMBER(\(ref))", cells, .bool(false)) }
        checkValue("ISTEXT(A2)", cells, .bool(true))
        checkValue("ISTEXT(A6)", cells, .bool(true))
        checkValue("ISNONTEXT(A7)", cells, .bool(true))
        checkValue("ISBLANK(A7)", cells, .bool(true))
        checkValue("ISBLANK(A6)", cells, .bool(false))
        checkValue("ISLOGICAL(A3)", cells, .bool(true))
        checkValue("ISERROR(A5)", cells, .bool(true))
        checkValue("ISERR(A5)", cells, .bool(false))
        checkValue("ISERR(A4)", cells, .bool(true))
        checkValue("ISNA(A5)", cells, .bool(true))
        checkValue("ISNA(A4)", cells, .bool(false))
        var imported = try XLSXReader.read(contentsOf: fixtureURL("IronCalc/arithmetic.xlsx"))
        let b1 = CellAddress(a1: "B1")!
        checkEqual(imported.sheets[1].cells[b1]?.formula?.source, "ISNUMBER(A1)", "Excel fixture formula")
        imported.enter(.value(.number(50)), at: CellAddress(a1: "A1")!, sheet: 1)
        Recalculator.recalculate(&imported)
        checkEqual(imported.sheets[1].cells[b1]?.value, .bool(true), "imported formula replaces its false cache")
        checkEqual(imported.sheets[1].cells[b1]?.formula?.status, .calculated, "imported formula recalculates")
    }

    group("functions: math") {
        checkValue("ROUND(2.5,0)", num("3"))
        checkValue("ROUND(-2.5,0)", num("-3"))
        checkValue("ROUND(1234.5678,-2)", num("1200"))
        checkValue("ROUND(1.005,2)", num("1.01"))            // Double 会得到 1.0（1.005 存不准），Decimal 不会
        checkValue("ROUNDUP(-2.1,0)", num("-3"))
        checkValue("ROUNDUP(2.01,1)", num("2.1"))
        checkValue("ROUNDDOWN(-2.9,0)", num("-2"))
        checkValue("INT(-2.5)", num("-3"))
        checkValue("INT(2.5)", num("2"))
        checkValue("ABS(-3)", num("3"))
        checkValue("MOD(-3,2)", num("1"))
        checkValue("MOD(3,-2)", num("-1"))
        checkValue("MOD(0.3,0.1)", num("0"))
        checkValue("MOD(1,0)", .error(.div0))
        checkValue("SQRT(16)", num("4"))
        checkValue("SQRT(-1)", .error(.num))
        checkValue("POWER(2,10)", num("1024"))
    }

    group("functions: aggregates") {
        let cells = ["A1": "1", "A2": "2", "A3": "'3", "A4": "TRUE", "A5": "", "B1": "10", "B2": "=1/0"]
        checkValue("SUM(A1:A5)", cells, num("3"))            // 区域里的文字 "3" 和 TRUE 不算
        checkValue("SUM(1,\"3\",TRUE)", num("5"))           // 直接写的都算
        checkValue("SUM(1,\"x\")", .error(.value))
        checkValue("SUM(A1:B2)", cells, .error(.div0))       // 错误往上传
        checkValue("AVERAGE(A1:A5)", cells, num("1.5"))
        checkValue("AVERAGE(A5)", cells, .error(.div0))
        checkValue("MIN(A1:A5,7)", cells, num("1"))
        checkValue("MAX(A5)", cells, num("0"))
        checkValue("COUNT(A1:A5,\"4\",\"x\")", cells, num("3"))
        checkValue("COUNTA(A1:A5)", cells, num("4"))
        checkValue("PRODUCT(A1:A2,5)", cells, num("10"))
        checkValue("SUMPRODUCT(A1:A2,B1:B1)", cells, .error(.value))
        checkValue("SUMPRODUCT({1,2;3,4},{1,1;1,2})", num("14"))
        let table = ["A1": "2", "A2": "3", "B1": "10", "B2": "20"]
        checkValue("SUMPRODUCT(A1:A2,B1:B2)", table, num("80"))
    }

    group("functions: conditions") {
        let cells = ["A1": "戊银分期", "A2": "丁行e享贷", "A3": "戊银现金", "A4": "甲行装修贷",
                     "B1": "42318.57", "B2": "25500", "B3": "25000", "B4": "45000",
                     "C1": "36", "C2": "24", "C3": "24", "C4": "60"]
        checkValue("SUMIF(A1:A4,\"戊银*\",B1:B4)", cells, num("67318.57"))
        checkValue("SUMIF(B1:B4,\">30000\")", cells, num("87318.57"))
        checkValue("COUNTIF(C1:C4,24)", cells, num("2"))
        checkValue("COUNTIF(A1:A4,\"<>戊银*\")", cells, num("2"))
        checkValue("COUNTIF(A1:A4,\"?行*\")", cells, num("2"))
        checkValue("SUMIFS(B1:B4,A1:A4,\"戊银*\",C1:C4,24)", cells, num("25000"))
        checkValue("COUNTIFS(A1:A4,\"戊银*\",B1:B4,\">30000\")", cells, num("1"))
        checkValue("AVERAGEIF(C1:C4,24,B1:B4)", cells, num("25250"))
        checkValue("AVERAGEIFS(B1:B4,C1:C4,\">100\")", cells, .error(.div0))
        checkValue("SUMIF(A1:A4,\"~*\",B1:B4)", cells, num("0"))
        checkValue("SUMIFS(B1:B4,A1:A3,\"戊银*\")", cells, .error(.value))   // 区域大小不一样
        checkValue("COUNTIF(D1:D4,\"\")", cells, num("4"))                    // 空格子算「等于空」
    }

    group("functions: logic") {
        checkValue("IF(1>0,\"yes\",\"no\")", .text("yes"))
        checkValue("IF(FALSE,1)", .bool(false))
        checkValue("IF(TRUE,,1)", num("0"))
        checkValue("IF(\"x\",1,2)", .error(.value))
        checkValue("IF(TRUE,1,1/0)", num("1"))             // 没选中的分支里的错误不影响
        checkValue("AND(TRUE,1,\"TRUE\")", .bool(true))
        checkValue("OR(FALSE,0)", .bool(false))
        checkValue("AND(A1:A2)", ["A1": "x"], .error(.value))   // 一个逻辑值都没有
        checkValue("NOT(0)", .bool(true))
        checkValue("IFERROR(1/0,\"div\")", .text("div"))
        checkValue("IFERROR(5,0)", num("5"))
        checkValue("IFS(1>2,\"a\",2>1,\"b\")", .text("b"))
        checkValue("IFS(FALSE,1)", .error(.na))
    }

    group("functions: lookup") {
        let cells = ["A1": "10", "A2": "20", "A3": "30", "B1": "ten", "B2": "twenty", "B3": "thirty",
                     "D1": "Apple", "D2": "Banana", "D3": "Cherry"]
        checkValue("VLOOKUP(20,A1:B3,2,FALSE)", cells, .text("twenty"))
        checkValue("VLOOKUP(25,A1:B3,2)", cells, .text("twenty"))
        checkValue("VLOOKUP(5,A1:B3,2)", cells, .error(.na))
        checkValue("VLOOKUP(20,A1:B3,3,FALSE)", cells, .error(.ref))
        checkValue("VLOOKUP(\"ban*\",D1:D3,1,FALSE)", cells, .text("Banana"))
        checkValue("MATCH(30,A1:A3,0)", cells, num("3"))
        checkValue("MATCH(25,A1:A3)", cells, num("2"))
        checkValue("MATCH(\"cherry\",D1:D3,0)", cells, num("3"))
        checkValue("MATCH(99,A1:A3,0)", cells, .error(.na))
        checkValue("INDEX(A1:B3,3,2)", cells, .text("thirty"))
        checkValue("INDEX(A1:A3,2)", cells, num("20"))
        checkValue("INDEX(A1:B1,2)", cells, .text("ten"))
        checkValue("INDEX(A1:B3,4,1)", cells, .error(.ref))
        checkValue("INDEX(A:A,50)", cells, num("0"))          // 用到的范围以外也是格子：空的显示 0
        checkValue("XLOOKUP(20,A1:A3,B1:B3)", cells, .text("twenty"))
        checkValue("XLOOKUP(25,A1:A3,B1:B3,\"none\")", cells, .text("none"))
        checkValue("XLOOKUP(25,A1:A3,B1:B3,,-1)", cells, .text("twenty"))
        checkValue("XLOOKUP(25,A1:A3,B1:B3,,1)", cells, .text("thirty"))
        checkValue("XLOOKUP(\"c*\",D1:D3,A1:A3,,2)", cells, num("30"))
        checkValue("XLOOKUP(99,A1:A3,B1:B3)", cells, .error(.na))
    }

    group("functions: dates") {
        checkValue("TODAY()", num("46303"))
        checkValue("DATE(2026,10,8)", num("46303"))
        checkValue("DATE(2025,13,1)", num("46023"))           // 第 13 个月是下一年 1 月
        checkValue("DATE(2025,3,0)", num("45716"))            // 第 0 天是上个月最后一天（2025-02-28）
        checkValue("DATE(125,1,1)", num("45658"))             // 0–1899 年加 1900
        checkValue("DATE(1900,2,29)", num("60"))              // 和 Excel 一样认那个不存在的日子
        checkValue("YEAR(46303)", num("2026"))
        checkValue("MONTH(46303.75)", num("10"))
        checkValue("DAY(46303)", num("8"))
        checkValue("EDATE(DATE(2025,1,31),1)", num("45716"))  // 1 月 31 日加一个月是 2 月 28 日
        checkValue("EOMONTH(DATE(2024,1,15),1)", num("45351"))   // 2024-02-29
        checkValue("EOMONTH(DATE(2024,3,15),-1)", num("45351"))
        checkValue("DATEDIF(DATE(2024,1,31),DATE(2024,3,1),\"M\")", num("1"))
        checkValue("DATEDIF(DATE(2020,5,10),DATE(2026,10,8),\"Y\")", num("6"))
        checkValue("DATEDIF(DATE(2020,5,10),DATE(2026,10,8),\"YM\")", num("4"))
        checkValue("DATEDIF(DATE(2020,5,10),DATE(2026,10,8),\"MD\")", num("28"))
        checkValue("DATEDIF(DATE(2026,1,1),DATE(2025,1,1),\"D\")", .error(.num))
        checkValue("DAYS(DATE(2026,10,8),DATE(2026,1,1))", num("280"))
        checkValue("YEAR(-1)", .error(.num))
    }

    group("functions: text") {
        checkValue("TEXT(0.02472,\"0.00%\")", .text("2.47%"))
        checkValue("TEXT(612300,\"0!.0,\"\"万\"\"\")", .text("61.2万"))
        checkValue("TEXT(\"45758\",\"yyyy年m月d日\")", .text("2025年4月11日"))
        checkValue("CONCAT(A1:B1,\"!\")", ["A1": "等额", "B1": "本息"], .text("等额本息!"))
        checkValue("CONCATENATE(\"a\",1,TRUE)", .text("a1TRUE"))
        checkValue("LEFT(\"丁行e享贷\",2)", .text("丁行"))
        checkValue("RIGHT(\"丁行e享贷\",3)", .text("e享贷"))
        checkValue("MID(\"甲行装修贷\",3,2)", .text("装修"))
        checkValue("LEN(\"等额本金\")", num("4"))
        checkValue("LEFT(\"abc\",-1)", .error(.value))
    }

    scalarFunctionChecks()
    scalarFormulaFileChecks()
    conditionalDependencyChecks()
}

@MainActor
private func scalarFunctionChecks() {
    group("functions: IFNA and SWITCH") {
        checkValue("IFNA(#N/A,7)", .number(7))
        checkValue("IFNA(#N/A,#REF!)", .error(.ref))
        checkValue("IFNA(7,1/0)", .number(7))
        checkValue("IFNA(1/0,#N/A)", .error(.div0))
        checkValue("IFNA(#VALUE!,7)", .error(.value))
        // 微软的说明写着空格子当 ""，Excel 实际给的是 0（IronCalc 的 IFNA.xlsx），以实际为准。
        checkValue("IFNA(A1,7)", .number(0))
        checkValue("IFNA(#N/A,A1)", .number(0))
        checkValue("IFNA(,7)", .number(0))
        checkValue("IFNA(#N/A,)", .number(0))
        checkValue("IFNA(\"\",7)", .text(""))
        checkValue("ISTEXT(IFNA(A1,7))", .bool(false))
        checkValue("SWITCH(\"ALPHA\",\"other\",1/0,\"alpha\",7,#REF!,9,#N/A)", .number(7))
        checkValue("SWITCH(1,1,7,1,8)", .number(7))
        checkValue("SWITCH(1,\"1\",7,TRUE,8,9)", .number(9))
        checkValue("SWITCH(\"abc\",\"a*\",7)", .error(.na))
        checkValue("SWITCH(2,1,1/0,3,#REF!,7)", .number(7))
        checkValue("SWITCH(2,1,7)", .error(.na))
        checkValue("SWITCH(#N/A,1,7,8)", .error(.na))
        checkValue("SWITCH(1,#REF!,8,1,7)", .error(.ref))
        checkValue("SWITCH(1,1,1/0,8)", .error(.div0))
        checkValue("SWITCH(2,1,7,1/0)", .error(.div0))
        checkValue("ISNUMBER(SWITCH(1,1,))", .bool(true))
        let pairs = Array(repeating: "1,0", count: 126).joined(separator: ",")
        checkValue("SWITCH(2,\(pairs),7)", .number(7))
        checkValue("SWITCH(2,\(pairs),2,7)", .error(.name))
        checkValue("_xlfn.IFNA(_xlfn.SWITCH(2,1,3),7)", .number(7))
        checkEqual(FormulaRewriter.storageForm("=SWITCH(1,1,IFNA(#N/A,7))"),
                   "_xlfn.SWITCH(1,1,_xlfn.IFNA(#N/A,7))", "Excel future function prefixes")
    }

    group("functions: lazy argument reads") {
        let cases: [(String, [Int], CellValue)] = [
            ("IFNA(A1+0,B1+0)", [0], .number(1)),
            ("IFNA(#N/A,B1+0)", [1], .number(2)),
            ("IFNA(#DIV/0!,B1+0)", [], .error(.div0)),
            ("SWITCH(2,1,A1+0,2,B1+0,C1+0,9,D1+0)", [1], .number(2)),
            ("SWITCH(3,1,A1+0,2,B1+0,D1+0)", [3], .number(4)),
            ("XLOOKUP(1,A1+0,B1+0)", [0, 1], .number(2)),
            ("COUNTIFS(COUNTIFS(COUNTIFS(A1+0,1),1),1)", [0], .number(1)),
        ]
        for (formula, columns, expected) in cases {
            let context = FunctionReadContext()
            let evaluator = Evaluator(context: context)
            checkEqual(evaluator.scalar(try FormulaParser.parse(formula)), expected, formula)
            checkEqual(context.readColumns, columns, "\(formula) reads only the needed arguments")
        }
    }

    group("functions: HLOOKUP") {
        let cells = ["A1": "10", "C1": "20", "D1": "20", "E1": "30", "A2": "ten", "C2": "first", "D2": "last",
                     "E2": "=#REF!", "A4": "Apple", "B4": "Banana", "C4": "*", "A5": "1", "B5": "2", "C5": "3"]
        checkValue("HLOOKUP(20,A1:E2,2,FALSE)", cells, .text("first"))
        checkValue("HLOOKUP(25,A1:E2,2)", cells, .text("last"))
        checkValue("HLOOKUP(5,A1:E2,2)", cells, .error(.na))
        checkValue("HLOOKUP(25,A1:E2,2,FALSE)", cells, .error(.na))
        checkValue("HLOOKUP(25,A1:E2,2,)", cells, .error(.na))
        checkValue("HLOOKUP(20,A1:E2,2,)", cells, .text("first"))
        checkValue("HLOOKUP(\"ban?na\",A4:C5,2,FALSE)", cells, .number(2))
        checkValue("HLOOKUP(\"~*\",A4:C5,2,FALSE)", cells, .number(3))
        checkValue("HLOOKUP(20,A1:E2,0)", cells, .error(.value))
        checkValue("HLOOKUP(20,A1:E2,3)", cells, .error(.ref))
        checkValue("HLOOKUP(20,A1:E1000,1000,FALSE)", cells, .number(0))
        checkValue("HLOOKUP(30,A1:E2,2,FALSE)", cells, .error(.ref))
        checkValue("HLOOKUP(#N/A,A1:E2,2)", cells, .error(.na))
        checkValue("HLOOKUP(10,#REF!,1)", .error(.ref))
        checkValue("HLOOKUP(10,A1:E2,#NUM!)", cells, .error(.num))
        checkValue("HLOOKUP(10,A1:E2,2,#DIV/0!)", cells, .error(.div0))
        checkValue("VLOOKUP(10,A1:Z2,26,FALSE)", cells, .number(0))
        let vertical = ["A1": "10", "A2": "20", "A3": "30", "B2": "twenty"]
        checkValue("VLOOKUP(25,A1:B3,2)", vertical, .text("twenty"))
        checkValue("VLOOKUP(25,A1:B3,2,)", vertical, .error(.na))
        checkValue("VLOOKUP(20,A1:B3,2,)", vertical, .text("twenty"))
    }

    group("functions: SUBSTITUTE checks result length before building text") {
        let limit = String(repeating: "a", count: 32_767)
        let twoFewer = String(repeating: "b", count: 32_765)
        let cells = ["A1": limit, "A2": limit + "b", "A3": twoFewer, "A4": twoFewer + "b",
                     "A5": String(repeating: "😀", count: 16_383)]
        checkValue("LEN(SUBSTITUTE(A1,\"a\",\"b\"))", cells, .number(32_767))
        checkValue("LEN(SUBSTITUTE(A2,\"b\",\"\"))", cells, .number(32_767))
        checkValue("SUBSTITUTE(A2,\"a\",\"b\")", cells, .error(.value))
        checkValue("LEN(SUBSTITUTE(\"aa\",\"a\",A3,2))", cells, .number(32_766))
        checkValue("LEN(SUBSTITUTE(\"aa\",\"a\",A4,2))", cells, .number(32_767))
        checkValue("SUBSTITUTE(\"aa\",\"a\",A1,2)", cells, .error(.value))
        checkValue("SUBSTITUTE(A1,\"a\",A1)", cells, .error(.value))
        checkValue("SUBSTITUTE(A2,\"z\",\"\",1)", cells, .error(.value))
        checkValue("SUBSTITUTE(\"😀😀\",\"😀\",\"b\",2)", .text("😀b"))
        checkValue("LEN(SUBSTITUTE(\"ab\",\"a\",A5))", cells, .number(16_384))
        checkValue("SUBSTITUTE(\"abb\",\"a\",A5,1)", cells, .error(.value))
    }

    group("functions: TRIM, FIND and SUBSTITUTE") {
        checkValue("TRIM(\"    hello     there  \")", .text("hello there"))
        checkValue("TRIM(\"   \" )", .text(""))
        checkValue("TRIM(\"  \t  A  \n  B  \u{00A0}  \")", .text("\t A \n B \u{00A0}"))
        checkValue("TRIM(\" \u{0301}  A\")", .text("\u{0301} A"))
        checkValue("TRIM(#N/A)", .error(.na))
        checkValue("FIND(\"B\",\"aBaB\",3)", .number(4))
        checkValue("FIND(\"*?\",\"a*?\")", .number(2))
        checkValue("FIND(\"B\",\"😀e\u{0301}B\")", .number(4))
        checkValue("FIND(\"\u{0301}\",\"e\u{0301}\",2)", .number(2))
        checkValue("FIND(\"\",\"abc\",4)", .number(4))
        checkValue("FIND(\"\",\"\")", .number(1))
        for formula in ["FIND(\"\",\"abc\",5)", "FIND(\"a\",\"abc\",0)", "FIND(\"a\",\"abc\",4)",
                        "FIND(\"a\",\"A\")", "FIND(\"a*\",\"abc\")", "FIND(\"a\",\"abc\",1E100)"] {
            checkValue(formula, .error(.value))
        }
        checkValue("FIND(\"a\",#REF!)", .error(.ref))
        checkValue("SUBSTITUTE(\"aAa\",\"a\",\"Z\")", .text("ZAZ"))
        checkValue("SUBSTITUTE(\"aaaaa\",\"aa\",\"b\",2.9)", .text("aaba"))
        checkValue("SUBSTITUTE(\"abc\",\"\",\"x\")", .text("abc"))
        checkValue("SUBSTITUTE(\"abc\",\"b\",\"\")", .text("ac"))
        checkValue("SUBSTITUTE(\"abc\",\"a\",\"x\",2)", .text("abc"))
        checkValue("SUBSTITUTE(\"abc\",\"a\",\"x\",1E100)", .text("abc"))
        checkValue("SUBSTITUTE(\"abc\",\"a\",\"x\",0.9)", .error(.value))
        checkValue("SUBSTITUTE(\"abc\",\"a\",#N/A)", .error(.na))
    }

    group("functions: WEEKDAY") {
        for (serial, expected) in [(0, 7), (1, 1), (59, 3), (60, 4), (61, 5)] {
            checkValue("WEEKDAY(\(serial))", .number(Decimal(expected)))
        }
        for (mode, expected) in [(1, 5), (2, 4), (3, 3), (11, 4), (12, 3), (13, 2), (14, 1), (15, 7), (16, 6), (17, 5)] {
            checkValue("WEEKDAY(61.9,\(mode))", .number(Decimal(expected)))
        }
        for formula in ["WEEKDAY(-0.1)", "WEEKDAY(2958466)", "WEEKDAY(61,4)", "WEEKDAY(61,0)", "WEEKDAY(61,18)"] {
            checkValue(formula, .error(.num))
        }
        checkValue("WEEKDAY(1,#N/A)", .error(.na))
        checkValue("WEEKDAY(#REF!)", .error(.ref))
        var workbook = Workbook(sheets: [makeSheet("Dates", id: 1, ["A1": "=WEEKDAY(0)", "A2": "=WEEKDAY(1,2)",
                                                                    "A3": "=WEEKDAY(2,3)", "A4": "=WEEKDAY(2957004)"])],
                                dateSystem: .from1904)
        Recalculator.recalculate(&workbook)
        for (row, expected) in [CellValue.number(6), .number(6), .number(6), .error(.num)].enumerated() {
            checkEqual(workbook.sheets[0].cells[row, 0]?.value, expected, "1904 system row \(row + 1)")
        }
    }

    group("functions: MEDIAN") {
        let cells = ["A1": "5", "A2": "1", "A3": "'100", "A4": "TRUE", "A6": "=#REF!"]
        checkValue("MEDIAN(A1:A5)", cells, .number(3))
        checkValue("MEDIAN(A1:A5,\"7\")", cells, .number(5))
        checkValue("MEDIAN(TRUE,\"5\",9)", .number(5))
        checkValue("MEDIAN(A3:A5)", cells, .error(.num))
        checkValue("MEDIAN(A1:A6)", cells, .error(.ref))
        checkValue("MEDIAN(1,\"invalid\")", .error(.value))
        checkValue("MEDIAN(1,#N/A)", .error(.na))
        checkValue("MEDIAN(8E127,9E127)", num("8.5E127"))
        checkValue("MEDIAN(1E-120,3E-120)", num("2E-120"))
        checkValue("MEDIAN(-9E127,9E127)", .number(0))
        let largest = Decimal.greatestFiniteMagnitude
        var sheet = Sheet(id: 1, name: "Extreme")
        sheet.cells[0, 0] = Cell(value: .number(largest))
        let workbook = Workbook(sheets: [sheet])
        checkEqual(FormulaEvaluation.evaluate("MEDIAN(A1,A1)", in: workbook, sheet: 0), .value(.number(largest)),
                   "averaging two maximum values does not overflow")
    }

    subtotalChecks()
}

@MainActor
private func subtotalChecks() {
    group("functions: SUBTOTAL operations and hidden rows") {
        var data = makeSheet("Data", id: 1, ["A1": "1", "A2": "2", "A3": "5", "A4": "text", "A5": "TRUE"])
        data.setHidden(true, .rows, 1...1)
        data.setHidden(true, .columns, 0...0)
        let workbook = Workbook(sheets: [data, Sheet(id: 2, name: "Summary")])
        let expected: [(Double, Double)] = [(8.0 / 3, 3), (3, 2), (5, 4), (5, 5), (1, 1), (10, 5),
                                           (sqrt(13.0 / 3), sqrt(8.0)), (sqrt(26.0 / 9), 2), (8, 6), (13.0 / 3, 8), (26.0 / 9, 4)]
        for (index, (all, visible)) in expected.enumerated() {
            for (code, value) in [(index + 1, all), (index + 101, visible)] {
                let formula = "SUBTOTAL(\(code),Data!A1:A5)"
                guard case .value(let result) = FormulaEvaluation.evaluate(formula, in: workbook, sheet: 1) else {
                    fail("could not calculate \(formula)")
                    continue
                }
                checkNumber(result, value, formula)
            }
        }
    }

    group("functions: SUBTOTAL errors, nested formulas and recalculation") {
        let cells = ["A1": "3", "A2": "=1/0", "A3": "=\"\"", "A4": "=TRIM(\" SUBTOTAL( \" )", "A5": "=SUBTOTAL(9,A2)"]
        for code in [0, 12, 100, 112] { checkValue("SUBTOTAL(\(code),A1)", cells, .error(.value)) }
        checkValue("SUBTOTAL(#N/A,A1)", cells, .error(.na))
        checkValue("SUBTOTAL(9,7)", .error(.value))
        checkValue("SUBTOTAL(9,#REF!)", .error(.ref))
        checkValue("SUBTOTAL(109,INDEX(A1:A3,2))", ["A1": "2", "A2": "3", "A3": "5"], .number(3))
        checkValue("SUBTOTAL(109,INDEX(A1:A3,4))", cells, .error(.ref))
        checkValue("SUBTOTAL(2,INDEX(A1:A3,2))", ["A2": "TRUE"], .number(0))
        checkValue("SUBTOTAL(9,A1:A2)", cells, .error(.div0))
        checkValue("SUBTOTAL(9,A1,A5)", cells, .number(3))
        checkValue("SUBTOTAL(2,A1:A5)", cells, .number(1))
        checkValue("SUBTOTAL(3,A1:A5)", cells, .number(4))
        checkValue("SUBTOTAL(6,A3:A4)", cells, .number(0))
        for code in [1, 7, 8, 10, 11] { checkValue("SUBTOTAL(\(code),A3:A4)", cells, .error(.div0)) }
        for code in [7, 10] { checkValue("SUBTOTAL(\(code),A1)", cells, .error(.div0)) }
        for code in [8, 11] { checkValue("SUBTOTAL(\(code),A1)", cells, .number(0)) }
        checkEqual(evaluate("SUBTOTAL(9,A:A)", at: "A1"), .error(.circular), "a subtotal cannot include its own cell")

        var data = makeSheet("Data", id: 1, ["A1": "3", "A2": "5", "A3": "=1+_xlfn.sUbToTaL(9,B1)",
                                            "A4": "=IF(FALSE,SUBTOTAL(9,A1),99)", "B1": "=Summary!A1", "B5": "=1/0"])
        data.setHidden(true, .rows, 4...4)
        let summary = makeSheet("Summary", id: 2, ["A1": "=SUBTOTAL(109,Data!A1:A4)", "A2": "=SUBTOTAL(9,Data!A:A)",
                                                 "A3": "=SUM(Data!A1:A4)", "A4": "=SUBTOTAL(109,Data!A1,Data!B5)",
                                                 "A5": "=SUBTOTAL(9,Data!A1,Data!B5)",
                                                 "A6": "=SUBTOTAL(109,INDEX(Data!A1:A4,2))", "A7": "=SUBTOTAL(9,INDEX(Data!A1:A4,3))"])
        var workbook = Workbook(sheets: [data, summary])
        let options = RecalcOptions(cache: RecalcCache())
        let report = Recalculator.recalculate(&workbook, options: options)
        check(report.circular.isEmpty, "nested subtotals do not create false cycles")
        checkEqual(workbook.sheets[1].cells[0, 0]?.value, .number(8), "only the detail rows are counted")
        checkEqual(workbook.sheets[1].cells[2, 0]?.value, .number(116), "SUM still includes formulas with SUBTOTAL")
        checkEqual(workbook.sheets[1].cells[3, 0]?.value, .number(3), "an error on a hidden row is skipped")
        checkEqual(workbook.sheets[1].cells[4, 0]?.value, .error(.div0), "code 9 propagates errors on manually hidden rows")
        checkEqual(workbook.sheets[1].cells[5, 0]?.value, .number(5), "INDEX preserves the referenced row")
        checkEqual(workbook.sheets[1].cells[6, 0]?.value, .number(0), "INDEX preserves the nested subtotal reference")
        checkEqual(FormulaEvaluation.evaluate("SUBTOTAL(109,Data!A1:A4)", in: workbook, sheet: 1), .value(.number(8)),
                   "single-formula evaluation also skips nested subtotals")
        workbook.setHidden(true, .rows, 1...1, sheet: 0)
        Recalculator.recalculate(&workbook, options: options)
        checkEqual(workbook.sheets[1].cells[0, 0]?.value, .number(3), "cached plan uses the current hidden rows")
        checkEqual(workbook.sheets[1].cells[1, 0]?.value, .number(8), "code 9 includes manually hidden data")
        checkEqual(workbook.sheets[1].cells[5, 0]?.value, .number(0), "INDEX's hidden row is skipped")
        workbook.setHidden(false, .rows, 1...1, sheet: 0)
        Recalculator.recalculate(&workbook, options: options)
        checkEqual(workbook.sheets[1].cells[0, 0]?.value, .number(8), "unhiding restores the contribution")
    }

    group("functions: SUBTOTAL distinguishes calls, text and uncertain formulas") {
        let named = makeSheet("SUBTOTAL (data)", id: 1, ["A1": "3"])
        var sheet = makeSheet("Summary", id: 2, ["A1": "='SUBTOTAL (data)'!A1", "A2": "=TRIM(\"SUBTOTAL(\")",
                                                "B1": "=SUBTOTAL(3,A1:A2)", "B3": "=SUBTOTAL(109,A3)",
                                                "B4": "=SUBTOTAL(109,A4)", "B5": "=SUBTOTAL(109,A5)"])
        sheet.cells[2, 0] = Cell(value: .number(18), formula: CellFormula(source: "IF([1]Ledger!A1,SUBTOTAL(9,C2:C8),0)",
                                                                     cachedValue: .number(18)))
        sheet.cells[3, 0] = Cell(value: .number(19), formula: CellFormula(source: "SUBTOTAL(9,[1]Ledger!A1:A9)", cachedValue: .number(19)))
        sheet.cells[4, 0] = sheet.cells[2, 0]
        sheet.setHidden(true, .rows, 4...4)
        sheet.cells[2, 1]?.formula?.cachedValue = .number(0)
        var workbook = Workbook(sheets: [named, sheet])
        let report = Recalculator.recalculate(&workbook)
        let cells = workbook.sheets[1].cells
        checkEqual(cells[0, 1]?.value, .number(2), "function text and quoted sheet names are not calls")
        checkEqual(cells[2, 1]?.value, .number(0), "uncertain inner formula preserves the outer cache")
        let deferred = FormulaLocation(sheet: 1, address: CellAddress(row: 2, column: 1))
        check(report.notRecalculated[deferred]?.contains("nested subtotal") == true, "uncertain outer formula reports a reason")
        checkEqual(cells[3, 1]?.value, .number(0), "a known call before unsupported syntax is skipped")
        checkEqual(cells[4, 1]?.value, .number(0), "uncertainty on an excluded row does not affect the result")
        guard case .unsupported = FormulaEvaluation.evaluate("SUBTOTAL(9,A3)", in: workbook, sheet: 1) else {
            fail("single formula evaluation must also report an uncertain subtotal")
            return
        }
    }
}

/// 参数求值是纯计算，用实际读了哪些格子来辨别分支有没有执行。
private final class FunctionReadContext: EvaluationContext {
    let currentSheet = 0
    let currentCell = CellAddress(row: 0, column: 25)
    let dateSystem: DateSystem = .from1900
    let todaySerial = 0
    private(set) var readColumns: [Int] = []

    func sheetIndex(named name: String) -> Int? { nil }

    func value(sheet: Int, at address: CellAddress) -> CellValue {
        readColumns.append(address.column)
        return .number(Decimal(address.column + 1))
    }

    func entries(in area: Area, filter: AreaEntryFilter) -> [(address: CellAddress, value: CellValue)] { [] }
    func usedRange(sheet: Int) -> CellRange? { nil }
}

@MainActor
func functionRegressionChecks() {
    rankOrderChecks()
}

@MainActor
func rankOrderChecks() {
    group("function: rankOrder") {
        for function in ["RANK", "RANK.EQ"] {
            for order in ["0.5", "-0.5"] {
                checkValue("\(function)(2,A1:A2,\(order))", ["A1": "1", "A2": "2"], num("2"))
            }
        }
    }
}
