import Foundation

/// iPhone、iPad 上写公式少打几个字（2026-12-17 作者定，Mac 不用）：
/// - 打完函数名（`=sum`）直接点格子：自动补上「(」再取引用，得到 `=sum(A2`；
/// - 在函数括号里接着点第二格：和第一格连成区域（`A2:A7`），再点就挪终点（`A2:A9`）；要分开的格子先打逗号；
/// - 提交时补上缺的右括号：`=sum(A2:A7` 存成 `=sum(A2:A7)`。
/// 只看光标左边的文字；字符串里的、读不懂的公式一律不动。
public enum FormulaTouchEntry {
    /// 光标左边紧挨着一个支持的函数名，右边没有别的操作数时，在光标处补「(」。返回新文字和补完后的光标；不适用返回 nil。
    public static func openingCall(in text: String, selection: NSRange) -> (text: String, caret: NSRange)? {
        guard text.hasPrefix("="), selection.length == 0, selection.location > 1,
              let range = Range(selection, in: text) else { return nil }
        if let next = text[range.upperBound...].first(where: { !$0.isWhitespace }),
           !")+-*/^&%,:<>=;}".contains(next) { return nil }
        let left = text[..<range.lowerBound]
        var start = left.endIndex
        while start > left.startIndex, isNameCharacter(left[left.index(before: start)]) { start = left.index(before: start) }
        let name = String(left[start...])
        guard let first = name.first, first.isLetter || first == "_" else { return nil }
        // 名字前面只能是运算符、括号、逗号或空格：`Sheet1!SUM`、`$A`、`'…'` 这类不是函数名。
        if let before = left[..<start].last, !"=(+-*/^&,;<> {".contains(before) { return nil }
        guard FunctionLibrary.specs[FormulaParser.canonicalFunctionName(name)] != nil,
              (try? FormulaLexer.tokenize(String(left))) != nil else { return nil }
        let opened = (text as NSString).replacingCharacters(in: selection, with: "(")
        return (opened, NSRange(location: selection.location + 1, length: 0))
    }

    /// `location`（UTF-16）左边最里面一层没合上的括号是不是函数的括号。读不懂的公式按「不是」处理。
    public static func isInsideCall(_ text: String, at location: Int) -> Bool {
        guard text.hasPrefix("="), location <= text.utf16.count,
              let tokens = try? FormulaLexer.tokenize((text as NSString).substring(to: location)) else { return false }
        var calls: [Bool] = []
        for token in tokens {
            switch token.kind {
            case .function: calls.append(true)
            case .openParen: calls.append(false)
            case .closeParen: if !calls.isEmpty { calls.removeLast() }
            default: break
            }
        }
        return calls.last ?? false
    }

    /// 提交时补上缺的右括号。不是公式、读不懂、右括号多了，都原样返回。
    public static func closingParentheses(_ text: String) -> String {
        guard text.hasPrefix("="), let tokens = try? FormulaLexer.tokenize(text) else { return text }
        var depth = 0
        for token in tokens {
            switch token.kind {
            case .function, .openParen: depth += 1
            case .closeParen: depth -= 1
            default: break
            }
            if depth < 0 { return text }
        }
        return depth > 0 ? text + String(repeating: ")", count: depth) : text
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "." || character == "_"
    }
}
