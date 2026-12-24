import Foundation

/// 公式原文的改写：sheet 改名、删 sheet、写进文件时的写法。和 ReferenceShift 一样按词改，别的字符一个不动。
public enum FormulaRewriter {
    /// sheet 改名后，指向旧名字的引用换成新名字（要加引号的自动加）。sheet 名不分大小写，和 Excel 一样。
    public static func renameSheet(in formula: String, from old: String, to new: String) -> String {
        renameSheets(in: formula, renames: [(old, new)])
    }

    /// 按编辑开始时的表编号一次映射，避免多张表交换名字时把前一次改名的结果再次改掉。
    public static func renameSheets(in formula: String, renames: [(from: String, to: String)], removed: [String] = []) -> String {
        guard !renames.isEmpty || !removed.isEmpty else { return formula }
        return rewriteReferences(in: formula) { reference, original in
            guard let sheet = reference.sheet else { return nil }
            if removed.contains(where: { sheet.caseInsensitiveCompare($0) == .orderedSame }) { return "#REF!" }
            guard let rename = renames.first(where: { sheet.caseInsensitiveCompare($0.from) == .orderedSame }) else { return nil }
            return quotedSheetName(rename.to) + "!" + String(original[original.index(after: original.lastIndex(of: "!")!)...])
        }
    }

    /// sheet 删掉后，指向它的引用变成 #REF!（Excel 也这样：=Loan!A1 变成 =#REF!）。
    public static func removeSheet(in formula: String, named name: String) -> String {
        renameSheets(in: formula, renames: [], removed: [name])
    }

    /// 表格跟着 sheet 一起删掉以后，引用它们的地方变成 #REF!。
    static func removeTables(in formula: String, named names: Set<String>) -> String {
        rewriteTokens(in: formula) { kind, _ in
            switch kind {
            case .structured(let reference): reference.table.map { names.contains(ReferenceBinder.key($0)) } == true ? "#REF!" : nil
            case .name(let name): names.contains(ReferenceBinder.key(name)) ? "#REF!" : nil
            default: nil
            }
        }
    }

    /// 表格的列改了名字，引用这一列的表格引用跟着改。`inside` 是公式所在的表格：不写表格名字的 `[@Amount]` 指它。
    public static func renameTableColumns(in formula: String, _ rename: TableColumnRename, inside table: String?) -> String {
        rewriteTokens(in: formula) { kind, _ in
            guard case .structured(var reference) = kind, let owner = reference.table ?? table,
                  ReferenceBinder.key(owner) == ReferenceBinder.key(rename.table) else { return nil }
            let first = reference.firstColumn.flatMap(rename.newName), last = reference.lastColumn.flatMap(rename.newName)
            guard first != nil || last != nil else { return nil }
            reference.firstColumn = first ?? reference.firstColumn
            reference.lastColumn = last ?? reference.lastColumn
            return reference.text
        }
    }

    /// 输入的公式换成文件里的写法：`[@Amount]`、`Table1[@Amount]` 是 Excel 界面上的简写，文件里要写表格名字和 [#This Row]，
    /// 照简写存 Excel 打不开。`table` 是公式所在的表格。
    static func canonicalTableReferences(in formula: String, inside table: String?) -> String {
        guard formula.contains("[") else { return formula }
        return rewriteTokens(in: formula) { kind, original in
            guard case .structured(var reference) = kind, reference.table != nil || table != nil else { return nil }
            reference.table = reference.table ?? table
            return reference.sections == [.thisRow] || original.first == "[" ? reference.text : nil
        }
    }

    /// 插删行列以后改公式里的引用（设计第 11 条）：指向 `sheet` 的引用按 `shift` 挪，指向被删掉的格子的变成 #REF!
    /// （带 sheet 名的写成 `Loan!#REF!`，和 Excel 一样）。`local` 表示公式就在这张 sheet 上：不写 sheet 名的引用也指它。
    /// 没变的引用一个字不动（原文里的小写、多余的 $ 都留着）。切不了词返回 nil：调用方不能悄悄跳过，引用会对不上。
    public static func shiftLines(in formula: String, sheet: String, local: Bool, _ shift: LineShift) -> String? {
        guard let tokens = try? FormulaLexer.tokenize(formula) else { return nil }
        var result = ""
        var cursor = formula.startIndex
        for token in tokens {
            guard case .reference(let reference) = token.kind,
                  reference.sheet.map({ $0.caseInsensitiveCompare(sheet) == .orderedSame }) ?? local else { continue }
            let moved = shifted(reference, shift)
            guard moved != reference else { continue }
            let original = formula[token.range]
            let prefix = reference.sheet == nil ? "" : String(original[...original.lastIndex(of: "!")!])
            result.append(contentsOf: formula[cursor..<token.range.lowerBound])
            result += prefix
            result += moved.map(ReferenceShift.render) ?? "#REF!"
            cursor = token.range.upperBound
        }
        return result + formula[cursor...]
    }

    /// 一个引用插删行列以后的样子；指向的格子整个被删掉（或挤出表外）是 nil。整列引用不受插删行影响，整行引用不受插删列影响。
    static func shifted(_ reference: ReferenceToken, _ shift: LineShift) -> ReferenceToken? {
        let rows = shift.axis == .rows
        func line(_ point: ReferencePoint) -> Int? { rows ? point.row : point.column }
        func set(_ point: inout ReferencePoint, _ value: Int) {
            if rows { point.row = value } else { point.column = value }
        }
        var moved = reference
        guard let first = line(reference.start) else { return reference }
        guard let end = reference.end else {
            guard let mapped = shift.map(first) else { return nil }
            set(&moved.start, mapped)
            return moved
        }
        guard let second = line(end), var movedEnd = moved.end else { return reference }
        // 原文可能倒着写（B9:A1），挪完按原来的先后放回去。
        guard let span = shift.map(min(first, second)...max(first, second)) else { return nil }
        set(&moved.start, first <= second ? span.lowerBound : span.upperBound)
        set(&movedEnd, first <= second ? span.upperBound : span.lowerBound)
        moved.end = movedEnd
        return moved
    }

    /// 写进 xlsx 的写法：不带开头的 "="；Excel 2010 以后才有的函数加上 `_xlfn.` 前缀，不加的话 Excel 打开是 #NAME?。
    public static func storageForm(_ formula: String) -> String {
        let text = formula.hasPrefix("=") ? String(formula.dropFirst()) : formula
        guard let tokens = try? FormulaLexer.tokenize(text) else { return text }
        var result = ""
        var cursor = text.startIndex
        for token in tokens {
            guard case .function(let name) = token.kind,
                  prefixedFunctions.contains(FormulaParser.canonicalFunctionName(name)),
                  !name.uppercased().hasPrefix("_XLFN.") else { continue }
            result += text[cursor..<token.range.lowerBound] + "_xlfn."
            cursor = token.range.lowerBound
        }
        return result + text[cursor...]
    }

    /// 我们支持的函数里，Excel 存文件时要加 `_xlfn.` 的那些（Excel 2010 以后新加的）。
    static let prefixedFunctions: Set<String> = ["CONCAT", "IFS", "XLOOKUP", "DAYS", "RANK.EQ", "IFNA", "SWITCH"]

    /// 公式里写 sheet 名：只有字母、数字、下划线、中文，而且不像格子地址、不以数字开头的，可以不加引号；
    /// 其余加单引号，名字里的单引号写两个。
    public static func quotedSheetName(_ name: String) -> String {
        let plain = !name.isEmpty
            && name.unicodeScalars.allSatisfy { FormulaLexer.isIdentifierContinue($0) && $0 != "." }
            && !FormulaLexer.isDigit(name.unicodeScalars.first!)
            && CellAddress(a1: name) == nil
            && !["TRUE", "FALSE"].contains(name.uppercased())
        return plain ? name : "'" + name.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// 逐个引用问 `replacement`：返回 nil 表示不改，否则用返回的文字替换这个引用的原文（含 sheet 前缀）。
    private static func rewriteReferences(in formula: String,
                                          _ replacement: (ReferenceToken, Substring) -> String?) -> String {
        rewriteTokens(in: formula) { kind, original in
            guard case .reference(let reference) = kind else { return nil }
            return replacement(reference, original)
        }
    }

    /// 逐个词问，别的字符一个不动。切不了词的公式原样返回。
    static func rewriteTokens(in formula: String, _ replacement: (FormulaToken.Kind, Substring) -> String?) -> String {
        guard let tokens = try? FormulaLexer.tokenize(formula) else { return formula }
        var result = ""
        var cursor = formula.startIndex
        for token in tokens {
            guard let replaced = replacement(token.kind, formula[token.range]) else { continue }
            result += formula[cursor..<token.range.lowerBound] + replaced
            cursor = token.range.upperBound
        }
        return result + formula[cursor...]
    }
}

/// sheet 名的规矩（Excel 的）：1–31 个字符；不能有 : \ / ? * [ ]；不能以单引号开头或结尾；不能叫 History；不能和别的重名（不分大小写）。
public enum SheetName {
    public enum Problem: Error, Equatable, Sendable {
        case empty
        case tooLong
        case invalidCharacter(Character)
        case apostropheAtEdge
        case reserved
        case duplicate
    }

    public static let maxLength = 31

    public static func problem(with name: String, among existing: [String], ignoring index: Int? = nil) -> Problem? {
        guard !name.isEmpty else { return .empty }
        guard name.count <= maxLength else { return .tooLong }
        if let bad = name.first(where: { ":\\/?*[]".contains($0) }) { return .invalidCharacter(bad) }
        if name.hasPrefix("'") || name.hasSuffix("'") { return .apostropheAtEdge }
        if name.caseInsensitiveCompare("History") == .orderedSame { return .reserved }
        for (position, other) in existing.enumerated() where position != index {
            if other.caseInsensitiveCompare(name) == .orderedSame { return .duplicate }
        }
        return nil
    }

    /// 复制 sheet 时的新名字：「Loan (2)」「Loan (3)」……超长就截短前面的部分。
    public static func copyName(of name: String, among existing: [String]) -> String {
        for number in 2... {
            let suffix = " (\(number))"
            let candidate = String(name.prefix(maxLength - suffix.count)) + suffix
            if problem(with: candidate, among: existing) == nil { return candidate }
        }
        return name
    }
}
