import Foundation
import SkyOPC

public enum WordListKind: Equatable, Sendable { case bullet, numbered }

/// 列表。Word 里编号的样子（每一级用什么符号、缩进多少）单独放在 numbering.xml，段落只写「第几号列表的第几级」。
extension WordFile {
    /// 段落属于哪个列表的第几级：自己写的，或者样式里带的。`numId` 是 0 表示明说不要编号。
    func numbering(of properties: MarkupElement?) -> (id: String, level: Int)? {
        let own = properties?.child("numPr")
        let level = own?.child("ilvl")?["val"].flatMap(Int.init)
        if let id = own?.child("numId")?["val"] { return id == "0" ? nil : (id, level ?? 0) }
        for style in styleSheet.chain(properties?.child("pStyle")?["val"] ?? styleSheet.defaultParagraph) {
            guard let number = style.element.child("pPr")?.child("numPr"), let id = number.child("numId")?["val"] else { continue }
            return id == "0" ? nil : (id, level ?? number.child("ilvl")?["val"].flatMap(Int.init) ?? 0)
        }
        return nil
    }

    static func numbering(_ id: String, level: Int, names: WordNames) -> MarkupElement {
        names.make("numPr", [], [.element(names.value("ilvl", String(level))), .element(names.value("numId", id))])
    }

    /// 某个列表某一级的定义（缩进、符号、格式）。
    func listLevel(_ id: String, _ level: Int) -> MarkupElement? {
        guard let root = root(of: "numbering"), let instance = root.elements.first(where: { $0.local == "num" && $0["numId"] == id }) else { return nil }
        let rank = String(level)
        if let own = instance.elements.first(where: { $0.local == "lvlOverride" && $0["ilvl"] == rank })?.child("lvl") { return own }
        let target = instance.child("abstractNumId")?["val"]
        return root.elements.first { $0.local == "abstractNum" && $0["abstractNumId"] == target }?
            .elements.first { $0.local == "lvl" && $0["ilvl"] == rank }
    }

    /// 段落属性里那个 `numPr` 指的级别的段落属性。
    func listIndent(_ number: MarkupElement) -> MarkupElement? {
        guard let id = number.child("numId")?["val"], id != "0" else { return nil }
        return listLevel(id, number.child("ilvl")?["val"].flatMap(Int.init) ?? 0)?.child("pPr")
    }

    func listKind(_ properties: MarkupElement?) -> WordListKind? {
        guard let list = numbering(of: properties) else { return nil }
        let format = listLevel(list.id, list.level)?.child("numFmt")?["val"]
        return format == "bullet" || format == nil ? .bullet : .numbered
    }

    /// 变成列表、换一种列表，或者（`nil`）变回普通段落。
    public mutating func setList(_ kind: WordListKind?, in selection: WordSelection) throws {
        let before = self
        guard let kind else {
            try changeProperties(in: selection) { own, names in
                let bare = own.replacingProperty("numPr", with: nil, order: WordOrder.paragraph)
                guard before.numbering(of: bare) != nil else { return bare }
                return bare.replacingProperty("numPr", with: Self.numbering("0", level: 0, names: names), order: WordOrder.paragraph)
            }
            return
        }
        let id = try list(kind, near: selection.start.paragraph)
        try changeProperties(in: selection) { own, names in
            let level = before.numbering(of: own)?.level ?? 0
            // 段落自己写的缩进会盖掉列表的，去掉才看得出层次。
            return own.replacingProperty("ind", with: nil, order: WordOrder.paragraph)
                .replacingProperty("numPr", with: Self.numbering(id, level: level, names: names), order: WordOrder.paragraph)
        }
    }

    /// 紧挨着的上一段是同一种列表就接着它编号，不是就另起一个。
    mutating func list(_ kind: WordListKind, near paragraph: Int) throws -> String {
        if let place = place(of: paragraph) {
            let siblings = place.parent.elements.filter(\.isParagraph)
            if let index = siblings.firstIndex(where: { $0.id == paragraph }), index > 0,
               let properties = siblings[index - 1].child("pPr"), listKind(properties) == kind, let list = numbering(of: properties) { return list.id }
        }
        return try newList(kind)
    }

    /// 登记一个新列表。项目符号的可以共用；带编号的每次都要新的一号，不然接着别处的往下数。
    mutating func newList(_ kind: WordListKind) throws -> String {
        let part = try numberingPart()
        guard let root = trees[part]?.root, let names = WordNames(root) else { throw WordEditError.unsupportedPlace }
        func number(_ element: MarkupElement, _ name: String) -> Int? { element[name].flatMap(Int.init).flatMap { $0 < 1_000_000_000 ? $0 : nil } }
        let abstracts = root.elements.filter { $0.local == "abstractNum" }
        let instances = root.elements.filter { $0.local == "num" }
        func isPlain(_ abstract: MarkupElement) -> Bool {
            guard let first = abstract.elements.first(where: { $0.local == "lvl" && $0["ilvl"] == "0" }), first.child("pStyle") == nil,
                  abstract.elements.filter({ $0.local == "lvl" }).count == 9, let format = first.child("numFmt")?["val"] else { return false }
            return kind == .bullet ? format == "bullet" : format == "decimal" && first.child("lvlText")?["val"] == "%1."
        }
        let abstract = abstracts.first(where: isPlain)
        if kind == .bullet, let abstract, let shared = instances.first(where: { $0.child("abstractNumId")?["val"] == abstract["abstractNumId"] && $0.child("lvlOverride") == nil }),
           let id = shared["numId"] { return id }
        var children = root.children
        let abstractID: Int
        if let known = abstract.flatMap({ number($0, "abstractNumId") }) {
            abstractID = known
        } else {
            abstractID = (abstracts.compactMap { number($0, "abstractNumId") }.max() ?? -1) + 1
            // abstractNum 都得排在 num 前面。
            let index = children.firstIndex { $0.element?.local == "num" || $0.element?.local == "numIdMacAtCleanup" } ?? children.count
            children.insert(.element(Self.definition(kind, id: abstractID, names: names)), at: index)
        }
        let id = (instances.compactMap { number($0, "numId") }.max() ?? 0) + 1
        var content: [MarkupNode] = [.element(names.value("abstractNumId", String(abstractID)))]
        if kind == .numbered {
            content.append(names.node("lvlOverride", [("ilvl", "0")], [.element(names.value("startOverride", "1"))]))
        }
        let index = children.firstIndex { $0.element?.local == "numIdMacAtCleanup" } ?? children.count
        children.insert(names.node("num", [("numId", String(id))], content), at: index)
        setRoot(root.with(children: children), of: part)
        return String(id)
    }

    /// 九级，和 Word 自己新建的列表一样的符号、编号和缩进。
    private static func definition(_ kind: WordListKind, id: Int, names: WordNames) -> MarkupElement {
        let bullets = [("\u{F0B7}", "Symbol"), ("o", "Courier New"), ("\u{F0A7}", "Wingdings")]
        let formats = ["decimal", "lowerLetter", "lowerRoman"]
        let levels = (0..<9).map { level -> MarkupNode in
            let indent = names.node("pPr", [], [names.node("ind", [("left", String(720 * (level + 1))), ("hanging", "360")])])
            var content = [names.node("start", [("val", "1")])]
            if kind == .bullet {
                let (symbol, font) = bullets[level % 3]
                content += [names.node("numFmt", [("val", "bullet")]), names.node("lvlText", [("val", symbol)]), names.node("lvlJc", [("val", "left")]), indent,
                            names.node("rPr", [], [names.node("rFonts", [("ascii", font), ("hAnsi", font), ("hint", "default")])])]
            } else {
                content += [names.node("numFmt", [("val", formats[level % 3])]), names.node("lvlText", [("val", "%\(level + 1).")]),
                            names.node("lvlJc", [("val", "left")]), indent]
            }
            return names.node("lvl", [("ilvl", String(level))], content)
        }
        return names.make("abstractNum", [("abstractNumId", String(id))], [names.node("multiLevelType", [("val", "hybridMultilevel")])] + levels)
    }

    private mutating func numberingPart() throws -> String {
        if let part = part(of: "numbering") {
            guard trees[part] != nil else { throw WordEditError.unsupportedPlace }
            return part
        }
        let part = newPartName("numbering", "xml")
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
            + "<w:numbering xmlns:w=\"\(wordNamespace)\"/>"
        add(try MarkupTree(Data(xml.utf8)), as: part)
        _ = try addRelationship(type: "numbering", target: String(part.dropFirst(folder.count)))
        try declareContentType("application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml", part: part)
        return part
    }

    /// 这份文件用的是过渡版还是严格版的命名空间，新部件要跟着它。
    var wordNamespace: String {
        trees[main]?.root.attributes.first { $0.name.hasPrefix("xmlns") && OfficeNamespace($0.value) == .word }?.value
            ?? "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    }

    /// 正文部件所在的目录（`word/`）。
    var folder: String { main.lastIndex(of: "/").map { String(main[...$0]) } ?? "" }

    func newPartName(_ stem: String, _ pathExtension: String) -> String {
        let taken = Set(added.map { $0.name.lowercased() } + trees.keys.map { $0.lowercased() })
        func isFree(_ name: String) -> Bool { !package.has(name) && !taken.contains(name.lowercased()) }
        let first = "\(folder)\(stem).\(pathExtension)"
        return isFree(first) ? first : (2...).lazy.map { "\(folder)\(stem)\($0).\(pathExtension)" }.first(where: isFree)!
    }
}
