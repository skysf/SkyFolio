import SkyOPC

/// 新做的元素用这份文件自己的前缀：多半是 `a:`、`p:`。
struct SlideNames: Sendable {
    let drawing: String
    let presentation: String
    let relationships: String

    init?(_ root: MarkupElement?) {
        guard let root else { return nil }
        func prefix(_ namespace: OfficeNamespace) -> String? {
            root.attributes.first { $0.name.hasPrefix("xmlns:") && OfficeNamespace($0.value) == namespace }.map { $0.local + ":" }
        }
        guard let drawing = prefix(.drawing), let relationships = prefix(.relationships) else { return nil }
        self.drawing = drawing
        self.relationships = relationships
        presentation = root.name.lastIndex(of: ":").map { String(root.name[...$0]) } ?? ""
    }

    /// DrawingML（`a:`）的属性都不带前缀。
    func a(_ local: String, _ attributes: [(String, String)] = [], _ children: [MarkupElement] = []) -> MarkupElement {
        MarkupElement(drawing + local, .drawing, attributes.map { MarkupAttribute($0.0, $0.1) }, children.map { .element($0) })
    }

    func p(_ local: String, _ attributes: [(String, String)] = [], _ children: [MarkupElement] = []) -> MarkupElement {
        MarkupElement(presentation + local, .presentation, attributes.map { MarkupAttribute($0.0, $0.1) }, children.map { .element($0) })
    }

    func r(_ local: String, _ value: String) -> MarkupAttribute { MarkupAttribute(relationships + local, value, namespace: .relationships) }

    func color(_ hex: String) -> MarkupElement { a("srgbClr", [("val", hex.uppercased())]) }
}

extension MarkupElement {
    /// PPT 里 `p:` 和 `a:` 两套元素套着用（`p:spPr` 里是 `a:xfrm`），找的时候两套都认。
    func find(_ local: String) -> MarkupElement? {
        for case .element(let element) in children where element.local == local && (element.namespace == .drawing || element.namespace == .presentation) { return element }
        return nil
    }

    /// 只留（或者去掉）某几个子元素。
    func without(_ names: Set<String>) -> MarkupElement {
        with(children: children.filter { $0.element.map { names.contains($0.local) } != true })
    }

    func without(attributes names: Set<String>) -> MarkupElement {
        with(attributes: attributes.filter { !($0.namespace == .none && names.contains($0.name)) })
    }

    func setting(_ name: String, _ value: String?) -> MarkupElement {
        value.map { setting(MarkupAttribute(name, $0)) } ?? without(attributes: [name])
    }

    /// 里面所有的元素，连自己。
    var family: [MarkupElement] { [self] + elements.flatMap(\.family) }

    /// 从里往外逐个改；返回 nil 的整个去掉。
    func rewritten(_ change: (MarkupElement) -> MarkupElement?) -> MarkupElement? {
        change(with(children: children.compactMap { node in
            guard let element = node.element else { return node }
            return element.rewritten(change).map { .element($0) }
        }))
    }
}

/// 各种属性里子元素的先后（ECMA-376 第 1 部分的 schema）。
enum SlideOrder {
    static let fills = ["noFill", "solidFill", "gradFill", "blipFill", "pattFill", "grpFill"]
    static let run = ["ln"] + fills + ["effectLst", "effectDag", "highlight", "uLnTx", "uLn", "uFillTx", "uFill", "latin", "ea", "cs", "sym",
                                       "hlinkClick", "hlinkMouseOver", "rtl", "extLst"]
    static let bullets = ["buClrTx", "buClr", "buSzTx", "buSzPct", "buSzPts", "buFontTx", "buFont", "buNone", "buAutoNum", "buChar", "buBlip"]
    static let paragraph = ["lnSpc", "spcBef", "spcAft"] + bullets + ["tabLst", "defRPr", "extLst"]
    static let shape = ["xfrm", "custGeom", "prstGeom"] + fills + ["ln", "effectLst", "effectDag", "scene3d", "sp3d", "extLst"]
    /// 演示文稿的根（`p:presentation`）。
    static let presentation = ["sldMasterIdLst", "notesMasterIdLst", "handoutMasterIdLst", "sldIdLst", "sldSz", "notesSz"]
}
