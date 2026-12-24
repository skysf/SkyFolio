import SkyOPC

/// 新做的元素用这份文件自己的前缀：多半是 `w:`，也有别的写法。
struct WordNames: Sendable {
    /// 元素名前面加的（`w:`，默认命名空间就是空的）。
    let element: String
    /// 属性名前面加的。Word 的属性都要带前缀，所以默认命名空间不够用。
    let attribute: String

    /// 根元素上没声明 Word 的前缀就返回 nil：拼不出合规矩的属性，这份文件不改。
    init?(_ root: MarkupElement) {
        let declared = root.attributes.first { $0.name.hasPrefix("xmlns:") && OfficeNamespace($0.value) == .word }?.local
        guard root.namespace == .word, let declared else { return nil }
        attribute = declared + ":"
        element = root.name.contains(":") ? declared + ":" : ""
    }

    func make(_ local: String, _ attributes: [(String, String)] = [], _ children: [MarkupNode] = []) -> MarkupElement {
        MarkupElement(element + local, .word, attributes.map { MarkupAttribute(attribute + $0.0, $0.1, namespace: .word) }, children)
    }

    func node(_ local: String, _ attributes: [(String, String)] = [], _ children: [MarkupNode] = []) -> MarkupNode {
        .element(make(local, attributes, children))
    }

    /// `<w:val>` 是开关或者一个值的那种（`<w:b/>`、`<w:jc w:val="center"/>`）。
    func value(_ local: String, _ value: String?) -> MarkupElement {
        make(local, value.map { [("val", $0)] } ?? [])
    }

    /// 一段字。前后有空格的要声明保留，不然 Word 会去掉。
    func text(_ string: String) -> MarkupElement {
        let keepsSpace = string.first?.isWhitespace == true || string.last?.isWhitespace == true
        let attributes = keepsSpace ? [MarkupAttribute("xml:space", "preserve", namespace: .other)] : []
        return MarkupElement(element + "t", .word, attributes, [.text(string)])
    }
}

extension MarkupElement {
    var isRun: Bool { namespace == .word && local == "r" }
    var isParagraph: Bool { namespace == .word && local == "p" }
    var isTable: Bool { namespace == .word && local == "tbl" }

    /// 开关：`<w:b/>` 是开，`<w:b w:val="0"/>` 是关，没写是 nil。
    func toggle(_ name: String) -> Bool? { child(name).map { WordElement.onOff($0["val"] ?? "1") } }

    /// 文件里写的整数，夹在说得过去的范围里：坏文件里有接近整数上限的，一加就崩。
    func integer(_ name: String, _ range: ClosedRange<Int> = -1_000_000...1_000_000) -> Int? {
        self[name].flatMap(Int.init).map { min(range.upperBound, max(range.lowerBound, $0)) }
    }

    /// 段落标记的格式里去掉「这个标记是谁插入、谁删的」：那只说原来的那个标记。
    func withPlainMark() -> MarkupElement {
        guard let mark = child("rPr") else { return self }
        let kept = mark.withoutRevisions()
        return replacingProperty("rPr", with: kept.children.isEmpty ? nil : kept, order: WordOrder.paragraph)
    }

    func withoutRevisions() -> MarkupElement {
        with(children: children.filter { $0.element.map { ["ins", "del", "moveFrom", "moveTo", "rPrChange"].contains($0.local) } != true })
    }

    /// 换掉、加上或者去掉一个属性子元素（`new` 是 nil 就去掉）。Word 要求它们按固定的先后排：放错了位置，
    /// 有的它不认，有的整份文件都打不开。`order` 里没有的（新版 Word 的扩展）留在后面。
    func replacingProperty(_ name: String, with new: MarkupElement?, order: [String]) -> MarkupElement {
        var children = children
        if let index = children.firstIndex(where: { $0.element.map { $0.local == name && $0.namespace == namespace } == true }) {
            if let new { children[index] = .element(new) } else { children.remove(at: index) }
            return with(children: children)
        }
        guard let new else { return self }
        let rank = order.firstIndex(of: name) ?? order.count
        let position = children.firstIndex { node in
            guard let element = node.element else { return false }
            return (element.namespace == namespace ? order.firstIndex(of: element.local) ?? order.count : order.count) > rank
        }
        children.insert(.element(new), at: position ?? children.count)
        return with(children: children)
    }
}

/// 各种属性里子元素的先后（ECMA-376 第 1 部分的 schema）。
enum WordOrder {
    static let run = ["ins", "del", "moveFrom", "moveTo", "rStyle", "rFonts", "b", "bCs", "i", "iCs", "caps", "smallCaps", "strike", "dstrike", "outline",
                      "shadow", "emboss", "imprint", "noProof", "snapToGrid", "vanish", "webHidden", "color", "spacing", "w", "kern",
                      "position", "sz", "szCs", "highlight", "u", "effect", "bdr", "shd", "fitText", "vertAlign", "rtl", "cs", "em",
                      "lang", "eastAsianLayout", "specVanish", "oMath", "rPrChange"]
    static let paragraph = ["pStyle", "keepNext", "keepLines", "pageBreakBefore", "framePr", "widowControl", "numPr", "suppressLineNumbers",
                            "pBdr", "shd", "tabs", "suppressAutoHyphens", "kinsoku", "wordWrap", "overflowPunct", "topLinePunct",
                            "autoSpaceDE", "autoSpaceDN", "bidi", "adjustRightInd", "snapToGrid", "spacing", "ind", "contextualSpacing",
                            "mirrorIndents", "suppressOverlap", "jc", "textDirection", "textAlignment", "textboxTightWrap", "outlineLvl",
                            "divId", "cnfStyle", "rPr", "sectPr", "pPrChange"]
    static let cell = ["cnfStyle", "tcW", "gridSpan", "hMerge", "vMerge", "tcBorders", "shd", "noWrap", "tcMar", "textDirection",
                       "tcFitText", "vAlign", "hideMark", "headers", "cellIns", "cellDel", "cellMerge", "tcPrChange"]
    static let indent = ["start", "left", "end", "right", "hanging", "firstLine"]
}
