import Foundation
import SkyDocs
import SkyOPC

/// 整份里的页：加、复制、删、换先后，还有每页的备注。
extension SlideFile {
    private func editableDeck() throws -> (root: MarkupElement, list: MarkupElement?, names: SlideNames) {
        if let lock { throw EditError.locked(lock.message) }
        guard let root = draft.root(main), let names = SlideNames(root) else { throw EditError.unsupportedPlace }
        return (root, root.find("sldIdLst"), names)
    }

    private func entry(_ slide: Int) -> MarkupElement? { draft.root(main)?.find("sldIdLst")?.elements.first { $0.id == slide } }

    // MARK: - 分节（p14:sectionLst）：里面也按编号列着每一页，得跟着改

    private mutating func updateSections(_ change: ([MarkupElement], MarkupElement) -> [MarkupElement]) {
        guard let root = draft.root(main) else { return }
        let new = root.rewritten { element in
            guard element.local == "sldIdLst", element.namespace == .other else { return element }
            let others = element.children.filter { $0.element?.local != "sldId" }
            return element.with(children: change(element.elements.filter { $0.local == "sldId" }, element).map { .element($0) } + others)
        }
        if let new { draft.setRoot(new, of: main) }
    }

    /// 每一节里的那些编号，和它前一页放在同一节。
    private mutating func placeInSection(_ number: String, after previous: String?, before next: String?) {
        var isPlaced = false
        updateSections { entries, _ in
            guard !isPlaced else { return entries }
            func new(like entry: MarkupElement) -> MarkupElement { entry.renewed().setting("id", number) }
            if let previous, let index = entries.firstIndex(where: { $0["id"] == previous }) {
                isPlaced = true
                return Array(entries[...index]) + [new(like: entries[index])] + entries[(index + 1)...]
            }
            if previous == nil, let next, let index = entries.firstIndex(where: { $0["id"] == next }) {
                isPlaced = true
                return Array(entries[..<index]) + [new(like: entries[index])] + entries[index...]
            }
            return entries
        }
    }

    // MARK: - 加

    /// 登记一页，放在 `slide` 后面（nil 是最前面，不给就是最后）。
    private mutating func register(_ part: String, after slide: Int??) throws -> Int {
        let relationship = try draft.connect(main, to: part, type: "slide")
        let (root, list, names) = try editableDeck()
        var entries = list?.elements.filter { $0.local == "sldId" } ?? []
        let used = entries.compactMap { $0.integer("id", 0...Int(Int32.max)) }
        var number = max(255, used.max() ?? 255) + 1
        if number >= 2_147_483_647 { number = (256...).first { !used.contains($0) }! }
        let entry = MarkupElement(names.presentation + "sldId", .presentation, [MarkupAttribute("id", String(number)), names.r("id", relationship)])
        let index: Int = switch slide {
        case nil: entries.count
        case .some(nil): 0
        case .some(let id?): entries.firstIndex { $0.id == id }.map { $0 + 1 } ?? entries.count
        }
        let previous = index > 0 ? entries[index - 1]["id"] : nil, next = index < entries.count ? entries[index]["id"] : nil
        entries.insert(entry, at: index)
        let new = (list ?? names.p("sldIdLst")).with(children: entries.map { .element($0) })
        draft.setRoot(root.replacingProperty("sldIdLst", with: new, order: SlideOrder.presentation), of: main)
        placeInSection(String(number), after: previous, before: next)
        return entry.id
    }

    /// 能选的版式：名字、种类和部件名。
    public var layouts: [(name: String, type: String, part: String)] {
        let masters = draft.relationships(of: main).filter { !$0.isExternal && $0.hasType("slideMaster") }.map(\.target)
        return masters.flatMap { master in draft.relationships(of: master).filter { !$0.isExternal && $0.hasType("slideLayout") } }.compactMap { link in
            draft.root(link.target).map { ($0.find("cSld")?["name"] ?? "", $0["type"] ?? "", link.target) }
        }
    }

    /// 新的一页用哪个版式：同一套母版里、种类合适的。
    private func layout(_ types: [String], near slide: Int?) -> String? {
        let own = slide.flatMap { id in slides.first { $0.id == id } }.flatMap { linked($0.part, "slideLayout") }
        let master = own.flatMap { linked($0, "slideMaster") }
        let all = layouts, same = all.filter { master != nil && linked($0.part, "slideMaster") == master }
        for pool in [same, all] { for type in types { if let found = pool.first(where: { $0.type == type }) { return found.part } } }
        return own ?? all.first?.part
    }

    private static let slideType = "application/vnd.openxmlformats-officedocument.presentationml.slide+xml"

    /// 加一页空的：版式里有哪些占位符，就照样放哪些。
    @discardableResult
    public mutating func addSlide(after slide: Int??, layout: String? = nil) throws -> Int {
        let (root, _, names) = try editableDeck()
        let neighbour: Int? = if case .some(let id?) = slide { id } else { slides.last?.id }
        guard let layout = layout ?? self.layout(["obj", "tx", "titleOnly"], near: neighbour), let source = draft.root(layout) else { throw EditError.unsupportedPlace }
        var next = 2
        let shapes = Self.shapes(in: SlideScene.tree(source) ?? source).compactMap { shape -> MarkupElement? in
            guard let holder = Self.placeholder(of: shape), !["dt", "ftr", "sldNum", "hdr"].contains(holder.type) else { return nil }
            defer { next += 1 }
            var attributes = holder.type == "obj" ? [] : [("type", holder.type)]
            if let index = holder.index { attributes.append(("idx", index)) }
            let hasText = !["pic", "chart", "tbl", "dgm", "media", "clipArt"].contains(holder.type)
            return names.p("sp", [], [
                names.p("nvSpPr", [], [names.p("cNvPr", [("id", String(next)), ("name", Self.properties(of: shape)?["name"] ?? "Placeholder \(next - 1)")]),
                                       names.p("cNvSpPr", [], [names.a("spLocks", [("noGrp", "1")])]), names.p("nvPr", [], [names.p("ph", attributes)])]),
                names.p("spPr"),
            ] + (hasText ? [names.p("txBody", [], [names.a("bodyPr"), names.a("lstStyle"), names.a("p")])] : []))
        }
        let part = try addPart(Self.slideRoot(shapes, like: root, names: names), named: folder + "slides/slide", type: Self.slideType)
        _ = try draft.connect(part, to: layout, type: "slideLayout")
        recent = part
        return try register(part, after: slide)
    }

    private mutating func addPart(_ root: MarkupElement, named stem: String, type: String) throws -> String {
        let part = draft.newPartName(stem, "xml")
        draft.add(try MarkupTree(Data(("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n" + root.xml).utf8)), as: part)
        try draft.declare(type, for: part, byExtension: false)
        return part
    }

    /// 命名空间照着演示文稿自己的写：过渡版、严格版的网址不一样。
    private static func slideRoot(_ shapes: [MarkupElement], like root: MarkupElement, names: SlideNames, _ kind: String = "sld") -> MarkupElement {
        let declared = root.attributes.filter { $0.name.hasPrefix("xmlns") && [.drawing, .presentation, .relationships].contains(OfficeNamespace($0.value)) }
        let zero = names.a("xfrm", [], [names.a("off", [("x", "0"), ("y", "0")]), names.a("ext", [("cx", "0"), ("cy", "0")]), names.a("chOff", [("x", "0"), ("y", "0")]), names.a("chExt", [("cx", "0"), ("cy", "0")])])
        let tree = names.p("spTree", [], [
            names.p("nvGrpSpPr", [], [names.p("cNvPr", [("id", "1"), ("name", "")]), names.p("cNvGrpSpPr"), names.p("nvPr")]),
            names.p("grpSpPr", [], [zero]),
        ] + shapes)
        let map = names.p("clrMapOvr", [], [names.a("masterClrMapping")])
        return MarkupElement(names.presentation + kind, .presentation, declared, [.element(names.p("cSld", [], [tree])), .element(map)])
    }

    /// 原样复制一页，放在它后面。图片、图表和原来那页共用；备注另抄一份，批注不带。
    @discardableResult
    public mutating func duplicateSlide(_ slide: Int) throws -> Int {
        guard let source = slides.first(where: { $0.id == slide }), let root = draft.root(source.part) else { throw EditError.missingParagraph }
        if let lock { throw EditError.locked(lock.message) }
        let part = try copyPart(source.part, root, named: folder + "slides/slide", type: Self.slideType, skipping: ["notesSlide", "comments", "comment"]) { _ in nil }
        if let notes = notes(of: source.part), let page = draft.root(notes) {
            let copy = try copyPart(notes, page, named: folder + "notesSlides/notesSlide", type: Self.notesType, skipping: []) { $0 == source.part ? part : nil }
            _ = try draft.connect(part, to: copy, type: "notesSlide")
        }
        return try register(part, after: .some(slide))
    }

    /// 关系编号都照旧，里面引用的地方不用改。
    private mutating func copyPart(_ part: String, _ root: MarkupElement, named stem: String, type: String, skipping: [String], _ retarget: (String) -> String?) throws -> String {
        let copy = draft.newPartName(stem, "xml")
        var tree = try MarkupTree(Data(("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<x/>").utf8))
        tree.root = root.copied()
        draft.add(tree, as: copy)
        try draft.declare(type, for: copy, byExtension: false)
        for link in draft.relationships(of: part) where !skipping.contains(where: link.hasType) {
            try draft.connect(copy, to: retarget(link.target) ?? link.target, like: link)
        }
        return copy
    }

    // MARK: - 删、挪

    public mutating func deleteSlide(_ slide: Int) throws {
        let (root, list, _) = try editableDeck()
        guard slides.count > 1 else { throw EditError.lastSlide }
        guard let list, let entry = entry(slide), let relationship = entry.attribute("id", .relationships), let part = slides.first(where: { $0.id == slide })?.part else { throw EditError.missingParagraph }
        let number = entry["id"]
        // 页目录、自定义放映里的。
        let clean = root.replacing(list.id, with: [.element(list.with(children: list.children.filter { $0.element !== entry }))])?.rewritten { element in
            element.local == "sld" && element.namespace == .presentation && element.attribute("id", .relationships) == relationship ? nil : element
        }
        if let clean { draft.setRoot(clean, of: main) }
        updateSections { entries, _ in entries.filter { $0["id"] != number } }
        try draft.disconnect(main, relationship)
        // 别的页上跳到这一页的链接。
        for other in draft.loadedParts where other != main {
            for link in draft.relationships(of: other) where !link.isExternal && link.target == part && link.hasType("slide") {
                guard notes(of: part) != other, let page = draft.root(other) else { continue }
                let new = page.rewritten { element in
                    ["hlinkClick", "hlinkMouseOver", "hlinkHover"].contains(element.local) && element.attribute("id", .relationships) == link.id ? nil : element
                }
                if let new { draft.setRoot(new, of: other) }
                try draft.disconnect(other, link.id)
            }
        }
        try forgetTitles()
    }

    /// `docProps/app.xml` 里抄着每一页的标题：删掉的那一页不能还留在里面。它可有可无，PowerPoint 存的时候会重写。
    private mutating func forgetTitles() throws {
        guard let part = draft.relationships(of: "").first(where: { !$0.isExternal && $0.hasType("extended-properties") })?.target, draft.has(part) else { return }
        try? draft.load(part)
        guard let root = draft.root(part) else { return }
        draft.setRoot(root.without(["TitlesOfParts", "HeadingPairs", "Slides", "Notes", "HiddenSlides"]), of: part)
    }

    /// 挪到第几页（从 0 数）。
    public mutating func moveSlide(_ slide: Int, to index: Int) throws {
        let (root, list, _) = try editableDeck()
        guard let list, let entry = entry(slide) else { throw EditError.missingParagraph }
        var entries = list.elements.filter { $0.local == "sldId" }
        entries.removeAll { $0 === entry }
        let index = min(entries.count, max(0, index))
        entries.insert(entry, at: index)
        if let new = root.replacing(list.id, with: [.element(list.with(children: entries.map { .element($0) }))]) { draft.setRoot(new, of: main) }
        guard let number = entry["id"] else { return }
        updateSections { entries, _ in entries.filter { $0["id"] != number } }
        placeInSection(number, after: index > 0 ? entries[index - 1]["id"] : nil, before: index + 1 < entries.count ? entries[index + 1]["id"] : nil)
    }

    /// 新加的一页从哪里开始写。
    public func firstParagraph(on slide: Int) -> Int? {
        guard let part = slides.first(where: { $0.id == slide })?.part, let tree = SlideScene.tree(draft.root(part)) else { return nil }
        return Self.shapes(in: tree).lazy.compactMap { Self.paragraphs(in: $0).first?.id }.first
    }

    public mutating func setHidden(_ slide: Int, _ isHidden: Bool) throws {
        if let lock { throw EditError.locked(lock.message) }
        guard let part = slides.first(where: { $0.id == slide })?.part, let root = draft.root(part) else { throw EditError.missingParagraph }
        draft.setRoot(root.setting("show", isHidden ? "0" : nil), of: part)
    }

    // MARK: - 照 AI 写的内容加几页

    /// 一页的内容：一级、二级标题开新的一页，其余都是这一页的正文。
    static func pages(_ blocks: [RichBlock]) -> [(title: [RichRun]?, body: [RichBlock])] {
        var result: [(title: [RichRun]?, body: [RichBlock])] = []
        var startsNew = true
        for block in blocks {
            switch block {
            case .paragraph(.heading(let level), let runs) where level <= 2:
                result.append((runs, []))
                startsNew = false
            case .pageBreak: startsNew = true
            default:
                if startsNew { result.append((nil, [])); startsNew = false }
                result[result.count - 1].body.append(block)
            }
        }
        return result
    }

    /// 返回新加的每一页。
    @discardableResult
    public mutating func addSlides(_ blocks: [RichBlock], after slide: Int??) throws -> [Int] {
        var anchor = slide
        var result: [Int] = []
        for page in Self.pages(blocks) {
            let neighbour: Int? = if case .some(let id?) = anchor { id } else { slides.last?.id }
            let paragraphs = page.body.filter { if case .table = $0 { false } else { true } }
            let isFirst = slides.isEmpty
            // 整份的第一页、只有标题和一两行字的，用标题页；没有正文的用「仅标题」。
            let isCover = isFirst && page.body.count == paragraphs.count && paragraphs.count <= 2 && paragraphs.allSatisfy { if case .paragraph(.body, _) = $0 { true } else { false } }
            let types = isCover ? ["title", "obj", "tx"] : paragraphs.isEmpty && page.title != nil ? ["titleOnly", "obj", "tx"] : ["obj", "tx", "twoObj", "titleOnly"]
            let new = try addSlide(after: anchor, layout: layout(types, near: neighbour))
            try fill(new, title: page.title, body: paragraphs)
            for case .table(let rows, let hasHeader) in page.body { try addTable(rows, hasHeader: hasHeader, to: new, frame: tableFrame(on: new, hasText: !paragraphs.isEmpty)) }
            result.append(new)
            anchor = .some(new)
        }
        return result
    }

    private mutating func fill(_ slide: Int, title: [RichRun]?, body: [RichBlock]) throws {
        guard let part = slides.first(where: { $0.id == slide })?.part, let tree = SlideScene.tree(draft.root(part)) else { return }
        let holders = Self.shapes(in: tree).compactMap { shape in Self.placeholder(of: shape).map { (shape: shape, type: $0.type) } }
        func first(_ types: [String]) -> Int? {
            holders.first { types.contains($0.type) && $0.shape.find("txBody") != nil }.flatMap { Self.paragraphs(in: $0.shape).first?.id }
        }
        if let title {
            if let target = first(["title", "ctrTitle"]) { try replaceParagraph(target, with: [.paragraph(.body, title)]) }
            else { try addTextBox(to: slide, frame: SlideFrame(x: 36, y: 24, width: size.width - 72, height: 50), blocks: [.paragraph(.heading(1), title)]) }
        }
        guard !body.isEmpty else { return }
        guard let target = first(["obj", "body", "subTitle"]) else {
            try addTextBox(to: slide, frame: SlideFrame(x: 48, y: size.height * 0.25, width: size.width - 96, height: size.height * 0.6), blocks: body)
            return
        }
        let new = try replaceParagraph(target, with: body)
        // 正文占位符每段自带符号：本来就不是列表项的，去掉它。
        for (paragraph, block) in zip(new, body) {
            guard case .paragraph(let kind, _) = block else { continue }
            switch kind {
            case .body, .quote, .heading:
                if let place = place(of: paragraph), listKind(at: place) != nil { try setList(nil, in: RichSelection(at: RichPoint(paragraph: paragraph, offset: 0))) }
            case .bullet, .numbered: break
            }
        }
    }

    private func tableFrame(on slide: Int, hasText: Bool) -> SlideFrame {
        let top = size.height * (hasText ? 0.58 : 0.27)
        return SlideFrame(x: size.width * 0.07, y: top, width: size.width * 0.86, height: size.height * 0.3)
    }

    // MARK: - 备注

    private static let notesType = "application/vnd.openxmlformats-officedocument.presentationml.notesSlide+xml"

    public func notesText(of slide: Int) -> String? {
        guard let part = slides.first(where: { $0.id == slide })?.part, let notes = notes(of: part), let body = notesBody(notes) else { return nil }
        return Self.paragraphs(in: body).map { text(of: $0.id) ?? "" }.joined(separator: "\n")
    }

    /// 写备注的地方，没有就加上。返回第一段。
    @discardableResult
    public mutating func openNotes(of slide: Int) throws -> Int {
        let (root, _, names) = try editableDeck()
        guard let part = slides.first(where: { $0.id == slide })?.part else { throw EditError.missingParagraph }
        if let notes = notes(of: part) {
            if let body = notesBody(notes), let first = Self.paragraphs(in: body).first { return first.id }
            throw EditError.unsupportedPlace
        }
        let master = try notesMaster()
        let paragraph = names.a("p")
        func holder(_ id: Int, _ name: String, _ type: [(String, String)], _ rest: [MarkupElement]) -> MarkupElement {
            names.p("sp", [], [names.p("nvSpPr", [], [names.p("cNvPr", [("id", String(id)), ("name", name)]), names.p("cNvSpPr", [], [names.a("spLocks", type[0].1 == "sldImg" ? [("noGrp", "1"), ("noRot", "1"), ("noChangeAspect", "1")] : [("noGrp", "1")])]),
                                                      names.p("nvPr", [], [names.p("ph", type)])]), names.p("spPr")] + rest)
        }
        let page = Self.slideRoot([
            holder(2, "Slide Image Placeholder 1", [("type", "sldImg")], []),
            holder(3, "Notes Placeholder 2", [("type", "body"), ("idx", "1")], [names.p("txBody", [], [names.a("bodyPr"), names.a("lstStyle"), paragraph])]),
        ], like: root, names: names, "notes")
        let notes = try addPart(page, named: folder + "notesSlides/notesSlide", type: Self.notesType)
        _ = try draft.connect(notes, to: master, type: "notesMaster")
        _ = try draft.connect(notes, to: part, type: "slide")
        _ = try draft.connect(part, to: notes, type: "notesSlide")
        // 写出去又读回来的树，元素是新的编号。
        guard let body = notesBody(notes), let first = Self.paragraphs(in: body).first else { throw EditError.unsupportedPlace }
        return first.id
    }

    /// 整个换掉一页的备注；空的就是清空。
    public mutating func setNotes(of slide: Int, to text: String) throws {
        let first = try openNotes(of: slide)
        guard let place = place(of: first) else { throw EditError.missingParagraph }
        let others = Self.paragraphs(in: place.parent).map(\.id).filter { $0 != first }
        if !others.isEmpty { try deleteBlocks(others) }
        let lines = RichText.cleaned(text).trimmingCharacters(in: .newlines).components(separatedBy: "\n")
        try replaceParagraph(first, with: lines.map { .paragraph(.body, [RichRun($0)]) })
    }

    /// 备注母版。没有的话照 PowerPoint 的样子加一份：备注页必须连着它。
    private mutating func notesMaster() throws -> String {
        if let known = draft.relationships(of: main).first(where: { !$0.isExternal && $0.hasType("notesMaster") })?.target { return known }
        guard let theme = draft.relationships(of: main).first(where: { !$0.isExternal && $0.hasType("theme") })?.target ?? slides.first.flatMap({ linked($0.part, "slideLayout") }).flatMap({ linked($0, "slideMaster") }).flatMap({ linked($0, "theme") }),
              let colors = draft.root(theme) else { throw EditError.unsupportedPlace }
        let (root, _, names) = try editableDeck()
        // 两个母版不能共用一份主题。
        let ownTheme = draft.newPartName(folder + "theme/theme", "xml")
        var tree = try MarkupTree(Data("<x/>".utf8))
        tree.root = colors.copied()
        draft.add(tree, as: ownTheme)
        try draft.declare("application/vnd.openxmlformats-officedocument.theme+xml", for: ownTheme, byExtension: false)
        let master = try addPart(BlankPresentation.notesMaster(like: root, names: names), named: folder + "notesMasters/notesMaster", type: "application/vnd.openxmlformats-officedocument.presentationml.notesMaster+xml")
        _ = try draft.connect(master, to: ownTheme, type: "theme")
        let relationship = try draft.connect(main, to: master, type: "notesMaster")
        guard let now = draft.root(main) else { throw EditError.unsupportedPlace }
        let list = names.p("notesMasterIdLst", [], [MarkupElement(names.presentation + "notesMasterId", .presentation, [names.r("id", relationship)])])
        draft.setRoot(now.replacingProperty("notesMasterIdLst", with: list, order: SlideOrder.presentation), of: main)
        return master
    }
}
