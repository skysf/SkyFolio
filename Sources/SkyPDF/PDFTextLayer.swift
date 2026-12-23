import PDFKit

/// 页面上搜得到、复制得出的字。导出前后各数一遍，少了就是文字层坏了：画面看着正常，只有这样才发现得了。
enum PDFTextLayer {
    typealias Counts = [Unicode.Scalar: Int]

    /// 只数字母、汉字和数字：标点和空格各处写法不一，先后也不管，加了标注以后 PDFKit 给的顺序会变。
    static func counts(_ text: String?) -> Counts {
        PDFRadicals.plain(text ?? "").unicodeScalars.reduce(into: [:]) { counts, scalar in
            if scalar.properties.isAlphabetic || scalar.properties.numericType != nil { counts[scalar, default: 0] += 1 }
        }
    }

    /// before 里的字，after 里少了几个。
    static func missing(_ before: Counts, in after: Counts) -> Int { before.reduce(0) { $0 + max(0, $1.value - after[$1.key, default: 0]) } }

    /// 原来的字都还在。PDFKit 在标注旁边偶尔会少认一两个，所以留一点余地。
    static func keeps(_ original: PDFPage, in exported: PDFPage) -> Bool {
        let before = counts(original.string), total = before.values.reduce(0, +)
        return total == 0 || missing(before, in: counts(exported.string)) <= max(2, total / 100)
    }

    /// 加上去的字，照原样搜得到。比 keeps 严：标点和声调也算，一个都不能少，「：」读成「'」、泰文少一个声调，整句就搜不到了。
    /// 表情这类符号字体里没有对应的文字，不算；伸到页面外面的，外面那几个字本来就没有，也不算。
    static func isSearchable(_ markups: [PDFMarkup], in after: String?, before: String?, size: CGSize) -> Bool {
        let paper = CGRect(origin: .zero, size: size)
        let words = markups.compactMap { markup -> String? in
            guard paper.contains(markup.frame), case .text(let text) = markup.content else { return nil }
            return text.string
        }
        guard !words.isEmpty else { return true }
        let old = characters(before ?? ""), new = characters(after ?? "")
        return characters(words.joined(separator: " ")).allSatisfy { new[$0.key, default: 0] - old[$0.key, default: 0] >= $0.value }
    }

    /// 同一个字有几种写法的（全角半角、连着写的 fi、拆开写的声调）先化成一种。
    private static func characters(_ text: String) -> Counts {
        text.decomposedStringWithCompatibilityMapping.unicodeScalars.reduce(into: [:]) { counts, scalar in
            // 表情后面跟着的看不见的选择符也不算。
            guard !scalar.properties.isDefaultIgnorableCodePoint else { return }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .spaceSeparator, .lineSeparator, .paragraphSeparator, .otherSymbol, .modifierSymbol, .enclosingMark: break
            default: counts[scalar, default: 0] += 1
            }
        }
    }
}
