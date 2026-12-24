import SkyDocs
import SkyRichText
import SkySheetMCPKit
import SkySlides

/// AI 改 PPT 特有的几种：整页（加、删、挪、复制、隐藏）、形状（摆、删、加文本框）、备注。改字、表格和 Word 一样，在 AIOfficeTools。
@MainActor
enum AISlideTools {
    typealias Plan = AIOfficeTools.Plan<SlideFile>

    /// 不是这几种就返回 nil。
    static func plan(_ operation: String, _ arguments: AIToolArguments, raw: JSONValue, session: EditSession<SlideFile>, model: DocumentModel) throws -> Plan? {
        let file = session.file
        func text() throws -> String {
            guard let text = raw["text"]?.stringValue else { throw AIToolError("text must be a string.") }
            guard text.utf8.count <= 2 * 1024 * 1024 else { throw AIToolError("text is too long.") }
            return text
        }
        func blocks() throws -> [RichBlock] {
            let blocks = RichMarkdown.blocks(try text())
            guard !blocks.isEmpty else { throw AIToolError("There is nothing to add.") }
            return blocks
        }
        func check(_ actual: [String], _ what: String) throws {
            guard let expected = raw["expect"]?.stringValue else { throw AIToolError("\(operation) needs expect from read_document.") }
            guard actual.contains(where: { $0 == expected || AIMarkdownTools.fingerprint($0) == expected }) else {
                throw AIToolError("\(what) changed since you read it. Call read_document again; nothing was edited.")
            }
        }
        if operation == "append" {
            guard !arguments.has("block") else { throw AIToolError("Omit block for append.") }
            let content = try blocks()
            return Plan(stage: .append, run: { try $0.addSlides(content, after: nil) }, block: nil, before: "", after: try text())
        }
        let own: Set = ["move_slide", "duplicate_slide", "hide_slide", "set_notes", "add_text_box", "place"]
        guard let id = try arguments.string("block")?.lowercased(), let element = session.names.element(named: id) else {
            guard own.contains(operation) else { return nil }
            throw AIToolError("No block \(try arguments.string("block") ?? ""). Call read_document again.")
        }
        let slides = file.slides
        guard let index = slides.firstIndex(where: { $0.id == element }) else { return try shape(operation, arguments, id: id, element: element, session: session, check: check, isOwn: own.contains(operation)) }

        // 整页。
        let label = model.index(of: id).map { model.blocks[$0] }
        let expected = [label?.text, label?.markdown].compactMap { $0 }
        switch operation {
        case "insert_after":
            let content = try blocks()
            return Plan(stage: .insert, trail: [element], isAfter: true, run: { try $0.addSlides(content, after: .some(element)) }, block: id, before: "", after: try text())
        case "delete":
            // 只对标题不够：读完以后用户可能在这一页上又写了东西。指纹算的是整页的内容和备注。
            guard let expect = raw["expect"]?.stringValue else { throw AIToolError("delete needs expect: the fingerprint of \(id) from read_document.") }
            guard expect == AIMarkdownTools.fingerprint(contents(of: id, in: model)) else {
                throw AIToolError(expected.contains(expect) ? "To delete a whole slide, pass the fingerprint of \(id) from read_document; it covers everything on the slide."
                                  : "\(id) changed since you read it. Call read_document again; nothing was edited.")
            }
            return Plan(stage: .remove, trail: [element], run: { try $0.deleteSlide(element); return [] }, block: id, before: expected.first ?? "", after: "")
        case "move_slide":
            // 挪到哪一页后面；不给就是最前面。
            let after = try arguments.string("after")?.lowercased()
            let anchor = try after.map { name -> Int in
                guard let anchor = session.names.element(named: name), anchor != element, slides.contains(where: { $0.id == anchor }) else { throw AIToolError("after must be the id of another slide, such as s2. Omit it to move the slide to the front.") }
                return anchor
            }
            return Plan(stage: .look, trail: [element], run: { file in
                let rest = file.slides.filter { $0.id != element }
                try file.moveSlide(element, to: anchor.flatMap { anchor in rest.firstIndex { $0.id == anchor } }.map { $0 + 1 } ?? 0)
                return [element]
            }, block: id, before: "Slide \(index + 1)", after: after.map { "after \($0)" } ?? "first")
        case "duplicate_slide":
            return Plan(stage: .insert, trail: [element], isAfter: true, run: { [try $0.duplicateSlide(element)] }, block: id, before: "", after: "copy of \(id)")
        case "hide_slide":
            let isHidden = try arguments.bool("hidden") ?? true
            return Plan(stage: .look, trail: [element], run: { try $0.setHidden(element, isHidden); return [element] }, block: id, before: "", after: isHidden ? "hidden" : "shown")
        case "set_notes":
            let now = file.notesText(of: element) ?? "", new = try text()
            if !now.isEmpty || arguments.has("expect") { try check([now], "The notes of \(id)") }
            return Plan(stage: .replace, trail: [element, -element], run: { try $0.setNotes(of: element, to: new); return [element] }, block: id, before: now, after: new)
        case "add_text_box":
            let content = try blocks(), frame = try frame(arguments, on: file, from: nil)
            return Plan(stage: .insert, trail: [element, -1], run: { file in
                let first = try file.addTextBox(to: element, frame: frame, blocks: content)
                return file.topShape(of: first).map { [$0] } ?? []
            }, block: id, before: "", after: try text())
        default:
            throw AIToolError("\(operation) doesn't work on a slide. For \(id) use insert_after, delete, move_slide, duplicate_slide, hide_slide, set_notes or add_text_box.")
        }
    }

    /// 一整页的内容，算指纹用：每一块写的什么、在哪个形状上，还有备注。
    static func contents(of slide: String, in model: DocumentModel) -> String {
        guard let index = model.index(of: slide) else { return "" }
        let blocks = model.blocks[model.section(at: index)].map { [$0.id, $0.shape ?? "", $0.markdown].joined(separator: "\t") }
        return (blocks + model.annotations.filter { $0.anchors.contains(model.blocks[index].id) }.map(\.text)).joined(separator: "\n")
    }

    /// 形状上的：摆在哪、删掉。编号可以是形状的（x3），也可以是它里面的一段、一张图、一张表。
    private static func shape(_ operation: String, _ arguments: AIToolArguments, id: String, element: Int, session: EditSession<SlideFile>,
                              check: ([String], String) throws -> Void, isOwn: Bool) throws -> Plan? {
        let file = session.file
        switch operation {
        case "place":
            guard let shape = file.topShape(of: element), let old = file.frame(of: shape) else { throw AIToolError("\(id) has no position of its own.") }
            // 组里的东西按组自己的坐标摆，单独挪不动；挪的是整个组就得说清楚。
            if element != shape, file.innerShape(of: element) != shape {
                throw AIToolError("\(id) is part of a group. Use \(session.names.shapeName(of: shape)) to move the whole group.")
            }
            guard let frame = try frame(arguments, on: file, from: old) else { throw AIToolError("place needs x, y, width or height, in points from the top left of the slide.") }
            func shown(_ frame: SlideFrame) -> String { [frame.x, frame.y, frame.width, frame.height].map { String(Int($0.rounded())) }.joined(separator: ", ") }
            return Plan(stage: .look, trail: file.trail(to: shape), run: { try $0.setFrame(shape, frame); return [shape] }, block: id, before: shown(old), after: shown(frame))
        // 整个形状：文本框、图片、表格、图表。编号是一段字的，走删一段那条路。
        case "delete" where file.shape(element) != nil:
            let paragraphs = file.wholeParagraphs(in: element)
            let text = paragraphs.map { file.text(of: $0.start.paragraph) ?? "" }.joined(separator: "\n")
            let block = (try? session.model()).flatMap { model in model.index(of: id).map { model.blocks[$0] } }
            // 图片里没有字：不能拿空的对上「没有字」。
            try check(block.map { [$0.text, $0.markdown] } ?? (paragraphs.isEmpty ? [] : [text]), id)
            return Plan(stage: .remove, trail: file.trail(to: element), run: { try $0.deleteShape(element); return [] }, block: id, before: block?.text ?? text, after: "")
        case _ where isOwn: throw AIToolError("\(operation) needs a slide id such as s2.")
        case _ where id.hasPrefix("x"): throw AIToolError("\(id) is a whole shape. Use place or delete, or edit its paragraphs by their own ids.")
        default: return nil
        }
    }

    /// 没给的边照旧；新的文本框没说放哪，就由文件自己找地方。
    private static func frame(_ arguments: AIToolArguments, on file: SlideFile, from old: SlideFrame?) throws -> SlideFrame? {
        let x = try arguments.double("x"), y = try arguments.double("y"), width = try arguments.double("width"), height = try arguments.double("height")
        guard x != nil || y != nil || width != nil || height != nil else { return nil }
        for value in [x, y].compactMap({ $0 }) { guard (-5_000...5_000).contains(value) else { throw AIToolError("x and y are in points; the slide is \(Int(file.size.width)) by \(Int(file.size.height)).") } }
        for value in [width, height].compactMap({ $0 }) { guard (1...5_000).contains(value) else { throw AIToolError("width and height are in points, 1 to 5000.") } }
        var frame = old ?? SlideFrame(x: file.size.width * 0.1, y: file.size.height * 0.4, width: file.size.width * 0.4, height: 40)
        frame.x = x ?? frame.x
        frame.y = y ?? frame.y
        frame.width = width ?? frame.width
        frame.height = height ?? frame.height
        return frame
    }
}
