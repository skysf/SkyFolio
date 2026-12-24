import Foundation
import SkyDocs
import SkyOPC

/// AI 读到的内容：一页一块标题（s1、s2……），下面是这一页上的每段字、表格、图片，按从下往上的叠放先后，标题排最前。
/// 每块都说在哪个形状里（x3），挪、删形状时用这个编号。
extension SlideFile {
    public func model(names: BlockNames? = nil) throws -> DocumentModel {
        let names = names ?? BlockNames()
        var blocks: [DocumentBlock] = [], annotations: [DocumentAnnotation] = [], unreadable: Set<String> = []
        for (index, slide) in slides.enumerated() {
            guard let scene = SlideScene(self, part: slide.part), let own = SlideNames(scene.root), let tree = SlideScene.tree(scene.root) else { continue }
            let id = names.name(of: slide.id, kind: .slide)
            var inside: [DocumentBlock] = []
            let shapes = Self.shapes(in: tree)
            func isTitle(_ shape: MarkupElement) -> Bool { Self.placeholder(of: shape).map { ["title", "ctrTitle"].contains($0.type) } ?? false }
            for shape in shapes.filter(isTitle) + shapes.filter({ !isTitle($0) }) { read(shape, scene: scene, own: own, names: names, into: &inside, unreadable: &unreadable) }
            let title = shapes.first(where: isTitle).flatMap { $0.find("txBody") }.map { Self.paragraphs(in: $0).map { SlideParagraph($0, names: own).text }.joined(separator: " ") }?
                .replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) ?? ""
            let label = "Slide \(index + 1)" + (title.isEmpty ? "" : ": " + title) + (slide.isHidden ? " (hidden)" : "")
            blocks.append(DocumentBlock(id: id, kind: .slide, text: label, markdown: "# " + label, level: 1))
            blocks += inside
            if let notes = notesText(of: slide.id), !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                annotations.append(DocumentAnnotation(id: "n" + id.dropFirst(), kind: .notes, text: notes, anchors: [id]))
            }
        }
        return DocumentModel(blocks: blocks, annotations: annotations, unreadable: unreadable.sorted())
    }

    private func read(_ shape: MarkupElement, scene: SlideScene, own: SlideNames, names: BlockNames, into blocks: inout [DocumentBlock], unreadable: inout Set<String>) {
        let properties = Self.properties(of: shape)
        guard properties?["hidden"].map(SlideScene.isOn) != true else { return }
        let name = properties?["name"] ?? "", description = properties?["descr"] ?? ""
        func place(_ kind: String = "") -> String {
            let role = Self.placeholder(of: shape).map { Self.role($0.type) } ?? kind
            return [names.shapeName(of: shape.id), role, name.isEmpty ? "" : "“\(name)”"].filter { !$0.isEmpty }.joined(separator: " ")
        }
        switch shape.local {
        case "grpSp":
            for child in Self.shapes(in: shape) { read(child, scene: scene, own: own, names: names, into: &blocks, unreadable: &unreadable) }
        case "pic":
            blocks.append(DocumentBlock(id: names.name(of: shape.id, kind: .image), kind: .image, text: "[Picture: \(description.isEmpty ? name : description)]", shape: place()))
        case "graphicFrame":
            if let element = SlideTable.table(in: shape), let table = SlideTable(element, names: own) {
                let rows = table.cells.map { $0.map { cell in SlideTable.isMerged(cell) ? "" : Self.paragraphs(in: cell).map { SlideParagraph($0, names: own).text }.joined(separator: "\n") } }
                let first = element.find("tblPr")?["firstRow"].map(SlideScene.isOn) ?? false
                let content = DocumentTable(rows: rows, headerRows: first ? 1 : 0, merged: table.areas.map { .init(row: $0.row, column: $0.column, rows: $0.rows, columns: $0.columns) })
                let text = rows.map { $0.joined(separator: " | ") }.joined(separator: "\n")
                blocks.append(DocumentBlock(id: names.name(of: shape.id, kind: .table), kind: .table, text: text, table: content, shape: place()))
            } else {
                let uri = shape.find("graphic")?.find("graphicData")?["uri"] ?? ""
                let kind = uri.hasSuffix("/chart") || uri.contains("chartex") ? "Chart" : uri.hasSuffix("/diagram") ? "SmartArt" : uri.hasSuffix("/table") ? "Table" : "Object"
                unreadable.insert(kind == "Table" ? "irregular table" : kind == "Chart" ? "chart data" : kind == "SmartArt" ? "SmartArt text" : "embedded object")
                blocks.append(DocumentBlock(id: names.name(of: shape.id, kind: .unsupported), kind: .unsupported, text: "[\(kind): \(description.isEmpty ? name : description)]", shape: place()))
            }
        default:
            guard let body = shape.find("txBody") else { return }
            let paragraphs = Self.paragraphs(in: body), contents = paragraphs.map { SlideParagraph($0, names: own) }
            let isEmpty = contents.allSatisfy { $0.length == 0 }
            // 空的文本框不说；空的占位符要说：AI 往里填字得有编号。
            guard !isEmpty || Self.placeholder(of: shape) != nil else { return }
            let markers = SlidePage.markers(in: body, shape: shape, scene: scene)
            let type = Self.placeholder(of: shape)?.type ?? ""
            for (paragraph, content) in zip(paragraphs, contents) where content.length > 0 || (isEmpty && paragraph === paragraphs[0]) {
                let marker = markers[paragraph.id].map { $0 + " " } ?? "", indent = String(repeating: "  ", count: marker.isEmpty ? 0 : SlideScene.level(of: paragraph))
                let kind: DocumentBlock.Kind = ["title", "ctrTitle"].contains(type) ? .heading : .paragraph
                let base = scene.base(for: shape, level: SlideScene.level(of: paragraph))
                blocks.append(DocumentBlock(id: names.name(of: paragraph.id, kind: kind), kind: kind, text: indent + marker + content.shownText,
                                            markdown: indent + marker + RichMarkdown.written(content.runs(base: base, links: links(in: scene.part))), level: kind == .heading ? 2 : nil,
                                            shape: place(isEmpty ? "empty" : "") + (isEmpty && !type.isEmpty ? ", empty" : "")))
            }
        }
    }

    private func links(in part: String) -> [String: String] {
        Dictionary(draft.relationships(of: part).filter(\.isExternal).map { ($0.id, $0.target) }, uniquingKeysWith: { first, _ in first })
    }

    private static func role(_ type: String) -> String {
        switch type {
        case "title", "ctrTitle": "title"
        case "subTitle": "subtitle"
        case "body", "obj": "body"
        case "dt": "date"
        case "ftr": "footer"
        case "sldNum": "slide number"
        default: "placeholder"
        }
    }

    // MARK: - 页面上的位置（给 AI 摆东西用）

    /// 这一页上每个形状在哪、多大（磅，左上角是原点），从下往上。
    public func placements(on slide: Int) -> [(shape: Int, name: String, frame: SlideFrame)] {
        guard let part = slides.first(where: { $0.id == slide })?.part, let scene = SlideScene(self, part: part), let tree = SlideScene.tree(scene.root) else { return [] }
        return Self.shapes(in: tree).compactMap { shape in
            scene.frame(of: shape).map { (shape.id, Self.properties(of: shape)?["name"] ?? "", $0) }
        }
    }
}

extension SlideParagraph {
    /// 图片、公式这些整体算一个字的不给 AI 看那个占位的字符；域给它现在的字。
    var shownText: String {
        items.map { $0.kind == .object ? $0.origin?.find("t")?.text ?? "[equation]" : $0.text }.joined()
    }

    func runs(base: SlideTextLook, links: [String: String]) -> [RichRun] {
        items.map { item in
            guard item.kind != .object else { return RichRun(item.origin?.find("t")?.text ?? "[equation]") }
            func isOn(_ name: String, _ inherited: Bool) -> Bool { item.look?[name].map(SlideScene.isOn) ?? inherited }
            // 整段本来就粗的（标题）不标出来，只标比旁边粗的。
            return RichRun(item.text, bold: isOn("b", base.bold) && !base.bold, italic: isOn("i", base.italic) && !base.italic,
                           strike: item.look?["strike"].map { $0 != "noStrike" } ?? false,
                           link: item.look?.find("hlinkClick")?.attribute("id", .relationships).flatMap { links[$0] })
        }
    }
}
