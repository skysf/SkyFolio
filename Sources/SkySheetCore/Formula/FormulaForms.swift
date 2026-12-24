import Foundation

/// 同一个公式的两种写法：界面上看到的，和 xlsx 文件里存的。Excel 自己也是两套：
/// 新函数在文件里带前缀（`_xlfn._xlws.FILTER`），`D2#`、`@A1:A9` 在文件里是函数，LET 的名字带 `_xlpm.`。
/// 不写前缀，Excel 打开就是 #NAME?。
extension FormulaRewriter {
    /// Excel 2010 以后新加的函数，存文件时要带的前缀。只列我们会算的：不认识的函数原样留着。
    static let storagePrefixes: [String: String] = {
        var result: [String: String] = [:]
        for name in ["CONCAT", "IFS", "XLOOKUP", "DAYS", "RANK.EQ", "IFNA", "SWITCH", "XOR", "MAXIFS", "MINIFS", "XMATCH", "LET",
                     "SORTBY", "UNIQUE", "SEQUENCE", "TAKE", "DROP", "CHOOSEROWS", "CHOOSECOLS", "VSTACK", "HSTACK", "TOCOL", "TOROW",
                     "WRAPROWS", "WRAPCOLS", "EXPAND", "RANDARRAY", "TEXTJOIN", "TEXTBEFORE", "TEXTAFTER", "TEXTSPLIT", "UNICHAR",
                     "UNICODE", "ISOWEEKNUM", "SHEET", "SHEETS", "ISFORMULA", "CEILING.MATH", "FLOOR.MATH", "STDEV.S", "STDEV.P",
                     "VAR.S", "VAR.P", "PERCENTILE.INC", "QUARTILE.INC", "PERCENTILE.EXC", "QUARTILE.EXC", "MODE.SNGL",
                     "RANK.AVG", "FORECAST.LINEAR", "AGGREGATE", "ANCHORARRAY", "SINGLE"] {
            result[name] = "_xlfn."
        }
        for name in ["FILTER", "SORT"] { result[name] = "_xlfn._xlws." }
        return result
    }()

    private static let variablePrefix = "_xlpm."

    /// 写进 xlsx 的写法：不带开头的 "="。切不了词的原样返回。
    public static func storageForm(_ formula: String) -> String {
        let text = formula.hasPrefix("=") ? String(formula.dropFirst()) : formula
        guard let tokens = try? FormulaLexer.tokenize(text) else { return text }
        var edits = Edits(text)
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .function(let name):
                let upper = name.uppercased()
                if !upper.hasPrefix("_XLFN."), let prefix = storagePrefixes[upper] { edits.insert(prefix, at: token.range.lowerBound) }
            case .spill:
                if index > 0, case .reference(let reference) = tokens[index - 1].kind, reference.end != nil,
                   let colon = text[tokens[index - 1].range].lastIndex(of: ":") {
                    // `A1:F1#` 的 `#` 只管 F1，sheet 名要跟着写一遍。
                    let written = text[tokens[index - 1].range]
                    let sheet = written.lastIndex(of: "!").map { String(written[...$0]) } ?? ""
                    edits.insert("_xlfn.ANCHORARRAY(" + sheet, at: text.index(after: colon))
                    edits.replace(token.range, with: ")")
                    continue
                }
                guard let first = operandStart(endingAt: index - 1, in: tokens) else { continue }
                edits.insert("_xlfn.ANCHORARRAY(", at: tokens[first].range.lowerBound)
                edits.replace(token.range, with: ")")
            case .op("@"):
                guard let last = operandEnd(index + 1, tokens) else { continue }
                edits.replace(token.range, with: "_xlfn.SINGLE(")
                edits.insert(")", at: tokens[last].range.upperBound)
            default: continue
            }
        }
        for range in variables(in: tokens) where !text[range].hasPrefix(variablePrefix) { edits.insert(variablePrefix, at: range.lowerBound) }
        return edits.applied()
    }

    /// 界面上、给 AI 看的写法：`storageForm` 反过来。写回去的时候一字不差地变回文件里的写法。
    public static func displayForm(_ formula: String) -> String {
        guard formula.contains("_xl"), let tokens = try? FormulaLexer.tokenize(formula) else { return formula }
        var edits = Edits(formula)
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .function(let name):
                let plain = FormulaParser.canonicalFunctionName(name)
                guard storagePrefixes[plain] != nil, plain.count < name.count else { continue }
                // 里面是一个引用（或名字、函数）的才写成 #，@ 还能管一个 `A1:INDEX(…)`；复杂的留着函数的样子。
                if plain == "ANCHORARRAY" || plain == "SINGLE", let close = closing(index, in: tokens),
                   (plain == "SINGLE" ? operandEnd : spillableEnd)(index + 1, tokens) == close - 1 {
                    edits.replace(token.range, with: plain == "SINGLE" ? "@" : "")
                    edits.replace(tokens[close].range, with: plain == "SINGLE" ? "" : "#")
                } else {
                    let end = formula.index(token.range.lowerBound, offsetBy: name.count - plain.count)
                    edits.replace(token.range.lowerBound..<end, with: "")
                }
            case .name(let name) where name.hasPrefix(variablePrefix):
                edits.replace(token.range.lowerBound..<formula.index(token.range.lowerBound, offsetBy: variablePrefix.count), with: "")
            default: continue
            }
        }
        return edits.applied()
    }

    /// 两种写法解析出来是不是同一个公式。读不懂的没法比，当成一样（那种公式我们不换写法里的结构）。
    public static func meanTheSame(_ formula: String, _ other: String) -> Bool {
        guard let first = try? FormulaParser.parse(formula) else { return true }
        return plain(first) == (try? FormulaParser.parse(other)).map(plain)
    }

    /// LET 的名字在文件里带前缀，比的时候两边都去掉。
    private static func plain(_ node: FormulaNode) -> FormulaNode {
        switch node {
        case .name(let name): name.hasPrefix(variablePrefix) ? .name(String(name.dropFirst(variablePrefix.count))) : node
        case .negate(let operand): .negate(plain(operand))
        case .unaryPlus(let operand): .unaryPlus(plain(operand))
        case .percent(let operand): .percent(plain(operand))
        case .binary(let op, let left, let right): .binary(op, plain(left), plain(right))
        case .dynamicRange(let left, let right): .dynamicRange(plain(left), plain(right))
        case .call(let name, let arguments): .call(name, arguments.map(plain))
        case .number, .text, .bool, .error, .array, .reference, .structured, .missing, .binding, .variable: node
        }
    }

    // MARK: - 小工具

    /// 记下要改的几处，最后一次改完：边改边找，位置就乱了。
    private struct Edits {
        private let text: String
        private var changes: [(range: Range<String.Index>, new: String, order: Int)] = []

        init(_ text: String) { self.text = text }

        mutating func insert(_ new: String, at index: String.Index) { changes.append((index..<index, new, changes.count)) }
        mutating func replace(_ range: Range<String.Index>, with new: String) { changes.append((range, new, changes.count)) }

        func applied() -> String {
            guard !changes.isEmpty else { return text }
            var result = ""
            var cursor = text.startIndex
            // 同一个位置上，插入的在替换的前面；几个插入按记下的先后。
            for change in changes.sorted(by: { ($0.range.lowerBound, $0.range.upperBound, $0.order) < ($1.range.lowerBound, $1.range.upperBound, $1.order) }) {
                result += text[cursor..<change.range.lowerBound] + change.new
                cursor = change.range.upperBound
            }
            return result + text[cursor...]
        }
    }

    /// 从第 `index` 个词（函数名或左括号）起，配对的右括号是第几个词。
    private static func closing(_ index: Int, in tokens: [FormulaToken]) -> Int? {
        var depth = 0
        for position in index..<tokens.count {
            switch tokens[position].kind {
            case .function, .openParen: depth += 1
            case .closeParen:
                depth -= 1
                if depth == 0 { return position }
            default: continue
            }
        }
        return nil
    }

    /// 一个引用、名字，或者函数、括号的整个调用（连后面的 #），最后一个词是第几个。和 FormulaParser.spillable 一致。
    private static func spillableEnd(_ index: Int, _ tokens: [FormulaToken]) -> Int? {
        guard tokens.indices.contains(index) else { return nil }
        var end: Int
        switch tokens[index].kind {
        case .reference, .structured, .name: end = index
        case .function, .openParen:
            guard let close = closing(index, in: tokens) else { return nil }
            end = close
        default: return nil
        }
        while tokens.indices.contains(end + 1), tokens[end + 1].kind == .spill { end += 1 }
        return end
    }

    /// 上面那些，再连上用 `:` 拼在后面的（`A1:INDEX(…)`）。和 FormulaParser.operand 一致。
    private static func operandEnd(_ index: Int, _ tokens: [FormulaToken]) -> Int? {
        guard var end = spillableEnd(index, tokens) else { return nil }
        while tokens.indices.contains(end + 1), tokens[end + 1].kind == .colon {
            guard let next = spillableEnd(end + 2, tokens) else { return nil }
            end = next
        }
        return end
    }

    private static func operandStart(endingAt index: Int, in tokens: [FormulaToken]) -> Int? {
        guard tokens.indices.contains(index) else { return nil }
        guard tokens[index].kind == .closeParen else { return index }
        return (0..<index).last { closing($0, in: tokens) == index }
    }

    /// LET 起的名字出现在哪几处（起名的地方和用到的地方）。
    private static func variables(in tokens: [FormulaToken]) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        for (index, token) in tokens.enumerated() {
            guard case .function(let name) = token.kind, FormulaParser.canonicalFunctionName(name) == "LET",
                  let close = closing(index, in: tokens) else { continue }
            // 第 1、3、5……个参数是名字，最后一个是要算的式子。
            var names: Set<String> = []
            var depth = 0, argument = 0
            for position in (index + 1)..<close {
                switch tokens[position].kind {
                case .function, .openParen, .openBrace: depth += 1
                case .closeParen, .closeBrace: depth -= 1
                case .comma where depth == 0: argument += 1
                case .name(let variable) where depth == 0 && argument.isMultiple(of: 2) && tokens[position + 1].kind == .comma:
                    names.insert(ReferenceBinder.variableKey(variable))
                default: continue
                }
            }
            for position in (index + 1)..<close {
                if case .name(let variable) = tokens[position].kind, names.contains(ReferenceBinder.variableKey(variable)) {
                    result.append(tokens[position].range)
                }
            }
        }
        // 嵌套的 LET 会把同一处找到两次。
        var seen: Set<String.Index> = []
        return result.filter { seen.insert($0.lowerBound).inserted }
    }
}
