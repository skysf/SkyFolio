import Foundation

/// 把表单重新登记好。PDFKit 写出来的文件，栏都在页面上，但登记（AcroForm / Fields）不对（2026-12-24 实测，不加标注原样重写也这样）：
/// 有上级的栏一律没登记，登记了的指向另抄的一份、不是页面上那个栏，DA 和 DR 也没写。政府、银行的表单大多有上级。
///
/// 做法是在末尾补一段：Fields 指向页面上真正的栏，上下级和单选组按原文件重建。原来的字节一个不动。
/// 有一处认不出来或对不上就返回 false，什么都不补，调用方要告诉用户。
enum PDFFormRepair {
    private struct Widget {
        let reference: PDFSyntax.Reference
        let dictionary: PDFSyntax.Dictionary
        /// 单选组这类几个栏共一个字段的，字段那一份。
        let field: PDFSyntax.Dictionary?
    }

    private final class Node {
        var children: [(name: String, node: Node)] = []
        var widgets: [Widget] = []
        var original: PDFFormField?
    }

    /// names 是原文件登记过、现在还留在页面上的栏。
    static func register(in update: inout PDFUpdate, original: PDFFormTree, names: Set<String>, needsAppearances: Bool) -> Bool {
        let file = update.reader
        guard var catalog = file.dictionary(of: file.root), let widgets = widgets(in: file) else { return false }
        var groups: [(name: String, widgets: [Widget])] = [], places: [String: Int] = [:]
        for (name, widget) in widgets {
            if let index = places[name] { groups[index].widgets.append(widget) } else {
                places[name] = groups.count
                groups.append((name, [widget]))
            }
        }
        guard names.isSubset(of: groups.map(\.name)) else { return false }

        let root = Node()
        for group in groups {
            var node = root
            for part in original.paths[group.name] ?? [group.name] {
                guard node.widgets.isEmpty else { return false }
                if let next = node.children.first(where: { $0.name == part }) { node = next.node } else {
                    let next = Node()
                    node.children.append((part, next))
                    node = next
                }
            }
            guard node.children.isEmpty, node.widgets.isEmpty else { return false }
            node.widgets = group.widgets
            node.original = original.fields[group.name]
        }

        guard let fonts = fonts(for: widgets.map(\.widget.dictionary)) else { return false }

        func emit(_ node: Node, name: String, parent: PDFSyntax.Reference?) -> PDFSyntax.Reference {
            func finish(_ field: PDFSyntax.Dictionary) -> PDFSyntax.Dictionary {
                var field = field
                field["T"] = PDFSyntax.literal(name)
                field["Parent"] = parent?.bytes
                // 类型写在隔了两层的上级时，PDFKit 会漏写；多选列表的几个值它一个都不写。
                if let type = node.original?.type, !type.isEmpty, field["FT"] == nil { field["FT"] = Data("/\(type)".utf8) }
                if let values = node.original?.values, values.count > 1 {
                    field["V"] = PDFSyntax.list(values.map(PDFSyntax.literal))
                }
                return field
            }
            if node.widgets.count == 1, node.widgets[0].field == nil {
                update.set(node.widgets[0].reference, finish(node.widgets[0].dictionary))
                return node.widgets[0].reference
            }
            let own = update.reserve()
            var kids: [PDFSyntax.Reference] = [], field = PDFSyntax.Dictionary()
            if let first = node.widgets.first {
                // 属于字段的放在上级，属于这一个栏的（框、外观、勾没勾）留在下面。
                for key in fieldKeys { field[key] = first.field?[key] ?? node.widgets.lazy.compactMap { $0.dictionary[key] }.first }
                for widget in node.widgets {
                    var dictionary = widget.dictionary
                    for key in fieldKeys + ["T"] where key != "DA" { dictionary[key] = nil }
                    dictionary["Parent"] = own.bytes
                    update.set(widget.reference, dictionary)
                    kids.append(widget.reference)
                }
            } else {
                kids = node.children.map { emit($0.node, name: $0.name, parent: own) }
            }
            field["Kids"] = PDFSyntax.list(kids.map(\.bytes))
            update.set(own, finish(field))
            return own
        }
        let fields = root.children.map { emit($0.node, name: $0.name, parent: nil) }

        var form = PDFSyntax.Dictionary()
        form["Fields"] = PDFSyntax.list(fields.map(\.bytes))
        form["DA"] = Data("(/Helvetica 0 Tf 0 g)".utf8)
        form["DR"] = Data("<< /Font ".utf8) + fonts.bytes + Data(" >>".utf8)
        // 每个栏都有 PDFKit 画好的外观，就照原文件的写法；让阅读器重画的话，中文可能换成别的字体或变成方块。
        if needsAppearances || widgets.contains(where: { $0.widget.dictionary["AP"] == nil }) { form["NeedAppearances"] = Data("true".utf8) }
        if let old = PDFSyntax.Reference(catalog["AcroForm"]) { update.set(old, form) } else {
            let own = update.reserve()
            update.set(own, form)
            catalog["AcroForm"] = own.bytes
            update.set(file.root, catalog)
        }
        return true
    }

    /// 写在字段上、由它的栏共用的那些键。
    private static let fieldKeys = ["FT", "Ff", "V", "DV", "DA", "Q", "MaxLen", "Opt", "TU", "TM"]

    /// 各页上有名字的栏，按页和先后。结构和预想的不一样就返回 nil。
    private static func widgets(in file: PDFObjectReader) -> [(name: String, widget: Widget)]? {
        guard let pages = file.pages() else { return nil }
        var found: [(String, Widget)] = [], seen: Set<PDFSyntax.Reference> = []
        for page in pages {
            guard let annotations = page.dictionary["Annots"] else { continue }
            guard let items = PDFSyntax.items(file.resolved(annotations)) else { return nil }
            for item in items {
                guard let reference = PDFSyntax.Reference(item), let annotation = file.dictionary(of: reference) else { return nil }
                guard PDFSyntax.name(annotation["Subtype"]) == "Widget", seen.insert(reference).inserted else { continue }
                let parent = annotation["Parent"].flatMap { file.dictionary($0) }
                switch (PDFSyntax.text(annotation["T"]), PDFSyntax.text(parent?["T"])) {
                case (let name?, nil): found.append((name, Widget(reference: reference, dictionary: annotation, field: nil)))
                case (nil, let name?): found.append((name, Widget(reference: reference, dictionary: annotation, field: parent)))
                case (nil, nil): continue // 没有名字的栏本来就登记不了。
                default: return nil
                }
            }
        }
        return found
    }

    /// 每个栏的 DA 里用到的字体都要在 DR 里找得到，阅读器让用户改值时靠它。只写字体名，不嵌字体文件。
    private static func fonts(for widgets: [PDFSyntax.Dictionary]) -> PDFSyntax.Dictionary? {
        var names: Set<String> = ["Helvetica"]
        for widget in widgets {
            guard let look = widget["DA"] else { continue }
            guard let text = PDFSyntax.text(look) else { return nil }
            let parts = text.split(separator: " ")
            for (index, part) in parts.enumerated() where part == "Tf" && index >= 2 && parts[index - 2].hasPrefix("/") { names.insert(String(parts[index - 2].dropFirst())) }
        }
        var fonts = PDFSyntax.Dictionary()
        for name in names.sorted() {
            guard name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_+.,".contains($0)) }) else { return nil }
            let body: String
            if name.hasPrefix("ZapfDingbats") { body = "/Type1 /BaseFont /ZapfDingbats" }
            else if name == "Symbol" { body = "/Type1 /BaseFont /Symbol" }
            else if ["Helvetica", "Times", "Courier"].contains(where: name.hasPrefix) { body = "/Type1 /BaseFont /\(name) /Encoding /WinAnsiEncoding" }
            else if name.hasPrefix("PingFang") {
                // PDFKit 给中文栏用的字体。写成简体中文的标准字体集，别的系统才知道拿什么字体来替。
                body = """
                /Type0 /BaseFont /\(name) /Encoding /UniGB-UCS2-H /DescendantFonts [ << /Type /Font /Subtype /CIDFontType0 /BaseFont /\(name) /DW 1000 \
                /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 4 >> /FontDescriptor << /Type /FontDescriptor /FontName /\(name) /Flags 4 \
                /FontBBox [ -25 -254 1000 880 ] /ItalicAngle 0 /Ascent 880 /Descent -120 /CapHeight 880 /StemV 93 >> >> ]
                """
            } else { body = "/TrueType /BaseFont /\(name) /Encoding /WinAnsiEncoding" }
            fonts[name] = Data("<< /Type /Font /Subtype \(body) >>".utf8)
        }
        return fonts
    }
}
