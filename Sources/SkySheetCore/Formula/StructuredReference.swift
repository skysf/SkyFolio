import Foundation

/// 表格引用（Excel 叫结构化引用）：`Table1[Amount]`、`Table1[[#This Row],[Qty]:[Price]]`、`[@Amount]`。
/// 这里只管写法；指到哪几格由 ReferenceBinder 按工作簿里的表格算。
public struct StructuredReference: Hashable, Sendable {
    /// 按在表上从上到下的先后，`thisRow` 单独用。
    public enum Section: Int, CaseIterable, Sendable {
        case all, headers, data, totals, thisRow

        var keyword: String {
            switch self {
            case .all: "#All"
            case .headers: "#Headers"
            case .data: "#Data"
            case .totals: "#Totals"
            case .thisRow: "#This Row"
            }
        }
    }

    /// 不写名字的（`[@Amount]`）只能用在表格里面，是 nil。
    public var table: String?
    /// 空的就是数据行。
    public var sections: [Section]
    public var firstColumn: String?
    /// `[A]:[C]` 的右端；只有一列时是 nil。
    public var lastColumn: String?

    /// 从 `start` 处的 "[" 读到配对的 "]"，返回引用和后面的位置；写法不对返回 nil。
    /// 方括号里 `'` 转义后一个字符（`[`、`]`、`#`、`'`）。单层的列名去掉首尾空格，套了两层的不去（`Table1[[Total ]]`）。
    static func parse(_ scalars: [Unicode.Scalar], at start: Int, table: String?) -> (StructuredReference, Int)? {
        var index = start + 1
        var result = StructuredReference(table: table, sections: [])
        var peek: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }
        func skipSpaces() {
            while let scalar = peek, FormulaLexer.isWhitespace(scalar) { index += 1 }
        }
        /// 读到没转义的 "]"（吃掉它）。`isKeyword`：以没转义的 # 开头。
        func item() -> (text: String, isKeyword: Bool)? {
            var text = String.UnicodeScalarView()
            var isKeyword = false
            while let scalar = peek {
                index += 1
                switch scalar {
                case "]": return (String(text), isKeyword)
                case "[": return nil
                case "'":
                    guard let escaped = peek else { return nil }
                    text.append(escaped)
                    index += 1
                default:
                    if scalar == "#", text.allSatisfy(FormulaLexer.isWhitespace) { isKeyword = true }
                    text.append(scalar)
                }
            }
            return nil
        }
        func section(_ text: String) -> Section? {
            let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return Section.allCases.first { $0.keyword.caseInsensitiveCompare(keyword) == .orderedSame }
        }

        skipSpaces()
        if peek == "@" {
            result.sections = [.thisRow]
            index += 1
            skipSpaces()
        }
        if peek == "]" { return (result, index + 1) }
        guard peek == "[" else {
            guard let (text, isKeyword) = item() else { return nil }
            if isKeyword {
                guard result.sections.isEmpty, let only = section(text) else { return nil }
                result.sections = [only]
            } else {
                result.firstColumn = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return (result, index)
        }

        var inRange = false
        while peek == "[" {
            index += 1
            guard let (text, isKeyword) = item() else { return nil }
            if isKeyword {
                guard !inRange, result.firstColumn == nil, let next = section(text) else { return nil }
                result.sections.append(next)
            } else if inRange, result.lastColumn == nil {
                result.lastColumn = text
                inRange = false
            } else if result.firstColumn == nil {
                result.firstColumn = text
            } else {
                return nil
            }
            skipSpaces()
            switch peek {
            case "]" where !inRange:
                // [#This Row]、[#All] 只能单独用。
                let alone = result.sections.contains(.thisRow) || result.sections.contains(.all)
                guard result.sections.count <= 1 || !alone else { return nil }
                result.sections = Array(Set(result.sections)).sorted { $0.rawValue < $1.rawValue }
                return (result, index + 1)
            case ",": index += 1
            case ":" where result.firstColumn != nil && result.lastColumn == nil:
                inRange = true
                index += 1
            default: return nil
            }
            skipSpaces()
        }
        return nil
    }

    /// xlsx 里的写法。`[@Amount]` 是 Excel 界面上的简写，文件里要写成 `Table1[[#This Row],[Amount]]`，照简写存 Excel 打不开。
    public var text: String {
        func escaped(_ name: String) -> String {
            var result = ""
            for character in name {
                if "[]#'".contains(character) { result += "'" }
                result.append(character)
            }
            return result
        }
        let prefix = table ?? ""
        guard let firstColumn else {
            switch sections.count {
            case 0: return prefix + "[]"
            case 1: return prefix + "[\(sections[0].keyword)]"
            default: return prefix + "[" + sections.map { "[\($0.keyword)]" }.joined(separator: ",") + "]"
            }
        }
        if sections.isEmpty, lastColumn == nil, let edge = firstColumn.first, edge != "@", !edge.isWhitespace,
           firstColumn.last?.isWhitespace == false {
            return prefix + "[\(escaped(firstColumn))]"
        }
        var parts = sections.map { "[\($0.keyword)]" }
        parts.append("[\(escaped(firstColumn))]" + (lastColumn.map { ":[\(escaped($0))]" } ?? ""))
        return prefix + "[" + parts.joined(separator: ",") + "]"
    }
}
