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

    /// 加上去的字搜得到。表情符号没有文字，不算；伸到页面外面的，外面那几个字本来就没有，也不算。
    static func shows(_ markups: [PDFMarkup], added exported: PDFPage, to original: PDFPage) -> Bool {
        let paper = CGRect(origin: .zero, size: PDFPageGeometry(original).size), markups = markups.filter { paper.contains($0.frame) }
        var added = counts(exported.string)
        for (scalar, count) in counts(original.string) { added[scalar, default: 0] -= count }
        let wanted = counts(markups.compactMap { if case .text(let text) = $0.content { text.string } else { nil } }.joined(separator: " "))
        return missing(wanted, in: added) <= max(1, wanted.values.reduce(0, +) / 10)
    }
}
