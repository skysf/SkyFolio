import Foundation
import SkyOPC

/// 文本框里的字：打字、删、回车、格式、列表。一次改动只在一个文本框（或表格的一格）里。
extension SlideFile {
    // MARK: - 找

    static func paragraphs(in element: MarkupElement) -> [MarkupElement] {
        isParagraph(element) ? [element] : element.elements.flatMap(paragraphs)
    }

    /// 能改的一段，连同它在哪。
    func editable(_ id: Int) throws -> (place: Place, content: SlideParagraph) {
        if let lock { throw EditError.locked(lock.message) }
        guard let place = place(of: id), Self.isParagraph(place.element), let names = SlideNames(draft.root(place.part)) else { throw EditError.missingParagraph }
        // 作者锁了「不许改字」的形状。
        let locks = place.shape?.elements.first { $0.local.hasPrefix("nv") }?.elements.flatMap(\.elements).first { $0.local.hasSuffix("Locks") }
        guard locks?["noTextEdit"].map(SlideScene.isOn) != true else { throw EditError.unsupportedPlace }
        return (place, SlideParagraph(place.element, names: names))
    }

    public func text(of paragraph: Int) -> String? {
        guard let place = place(of: paragraph), Self.isParagraph(place.element), let names = SlideNames(draft.root(place.part)) else { return nil }
        return SlideParagraph(place.element, names: names).text
    }

    /// 选中的部分落在每一段里的哪几个字。两头得在同一个文本框里。
    func spans(of selection: RichSelection) throws -> [(paragraph: Int, range: Range<Int>)] {
        guard let place = place(of: selection.start.paragraph), let names = SlideNames(draft.root(place.part)) else { throw EditError.missingParagraph }
        let all = Self.paragraphs(in: place.parent)
        guard let first = all.firstIndex(where: { $0.id == selection.start.paragraph }), let last = all.firstIndex(where: { $0.id == selection.end.paragraph }) else {
            throw EditError.unsupportedPlace
        }
        guard first <= last else { throw EditError.missingParagraph }
        return all[first...last].enumerated().map { index, paragraph in
            let length = SlideParagraph(paragraph, names: names).length
            let lower = index == 0 ? min(selection.start.offset, length) : 0
            let upper = first + index == last ? min(selection.end.offset, length) : length
            return (paragraph.id, lower..<max(lower, upper))
        }
    }

    func scene(for place: Place) -> SlideScene? { SlideScene(self, part: place.part) }

    // MARK: - 打字

    @discardableResult
    public mutating func replaceText(in selection: RichSelection, with text: String, changes: [RichChange] = []) throws -> RichPoint {
        guard selection.start.paragraph == selection.end.paragraph else {
            let point = try delete(selection)
            return try replaceText(in: RichSelection(at: point), with: text, changes: changes)
        }
        var (place, content) = try editable(selection.start.paragraph)
        let look = changes.isEmpty ? nil : try self.look(changes, at: place)
        let start = min(selection.start.offset, content.length), end = min(selection.end.offset, content.length)
        let caret: Int
        if start < end {
            // 先写在选中的第一个字后面，再删掉选中的：新的字接着它的格式。
            let first = min(end, start + SlideParagraph.characterLength(in: content.text, at: start))
            let length = content.insert(text, at: first, look: look) - first
            content.delete((first + length)..<(end + length))
            content.delete(start..<first)
            caret = start + length
        } else {
            caret = content.insert(text, at: start, look: look)
        }
        replace(place, with: [.element(content.rebuilt())])
        return RichPoint(paragraph: selection.start.paragraph, offset: caret)
    }

    @discardableResult
    public mutating func delete(_ selection: RichSelection) throws -> RichPoint {
        guard !selection.isCollapsed else { return selection.start }
        var (place, first) = try editable(selection.start.paragraph)
        if selection.start.paragraph == selection.end.paragraph {
            first.delete(selection.start.offset..<selection.end.offset)
            replace(place, with: [.element(first.rebuilt())])
            return selection.start
        }
        _ = try spans(of: selection)
        let (_, last) = try editable(selection.end.paragraph)
        let children = place.parent.children
        guard let from = children.firstIndex(where: { $0.element?.id == selection.start.paragraph }), let to = children.firstIndex(where: { $0.element?.id == selection.end.paragraph }) else {
            throw EditError.unsupportedPlace
        }
        first.delete(selection.start.offset..<first.length)
        let (_, tail) = last.split(at: selection.end.offset)
        // 整段删到开头的，留下的是后一段：用它自己的样子。
        let keepsSecond = selection.start.offset == 0 && tail.length > 0
        first.append(tail)
        let merged = first.rebuilt(properties: .some(keepsSecond ? last.properties : first.properties))
        replace(Place(part: place.part, path: place.path.dropLast()), with: [.element(place.parent.with(children:
            Array(children[..<from]) + [.element(merged)] + Array(children[(to + 1)...])))])
        return selection.start
    }

    /// 在一段的开头按退格。有项目符号的先去掉符号，再按一次才接到上一段后面，和 PowerPoint 一样。
    public mutating func deleteBackward(at paragraph: Int) throws -> RichPoint {
        let (place, content) = try editable(paragraph)
        let start = RichPoint(paragraph: paragraph, offset: 0)
        let siblings = Self.paragraphs(in: place.parent)
        guard let index = siblings.firstIndex(where: { $0.id == paragraph }) else { throw EditError.missingParagraph }
        if content.length > 0, listKind(at: place) != nil {
            try setList(nil, in: RichSelection(at: start))
            return start
        }
        guard index > 0 else { return start }
        return try join(siblings[index - 1].id, paragraph)
    }

    public mutating func deleteForward(at paragraph: Int) throws -> RichPoint {
        let (place, content) = try editable(paragraph)
        let siblings = Self.paragraphs(in: place.parent)
        guard let index = siblings.firstIndex(where: { $0.id == paragraph }), index + 1 < siblings.count else { return RichPoint(paragraph: paragraph, offset: content.length) }
        return try join(paragraph, siblings[index + 1].id)
    }

    private mutating func join(_ first: Int, _ second: Int) throws -> RichPoint {
        var (place, head) = try editable(first)
        let (_, tail) = try editable(second)
        let children = place.parent.children, offset = head.length
        let merged: MarkupElement
        if head.length == 0 {
            merged = tail.element   // 空段落接上来的，留下有字的那一段
        } else {
            head.append(tail)
            merged = head.rebuilt()
        }
        guard let from = children.firstIndex(where: { $0.element?.id == first }), let to = children.firstIndex(where: { $0.element?.id == second }) else { throw EditError.missingParagraph }
        replace(Place(part: place.part, path: place.path.dropLast()), with: [.element(place.parent.with(children:
            Array(children[..<from]) + [.element(merged)] + Array(children[(to + 1)...])))])
        return RichPoint(paragraph: merged.id, offset: offset)
    }

    /// 回车：拆成两段，样子一样。
    @discardableResult
    public mutating func insertBreak(in selection: RichSelection) throws -> RichPoint {
        let point = try delete(selection)
        let (place, content) = try editable(point.paragraph)
        let own = content.properties
        let (head, tail) = content.split(at: point.offset)
        if point.offset == 0, content.length > 0 {
            // 光标在最前面：上面多一个空段落，字还是原来那一段（AI 手里的编号也就还对得上）。
            replace(place, with: [.element(head.rebuiltAsNew(properties: own)), .element(place.element)])
            return point
        }
        let new = tail.rebuiltAsNew(properties: own)
        replace(place, with: [.element(head.rebuilt()), .element(new)])
        return RichPoint(paragraph: new.id, offset: 0)
    }

    // MARK: - 字的格式

    public mutating func format(_ selection: RichSelection, _ change: RichChange) throws {
        for (paragraph, range) in try spans(of: selection) {
            var (place, content) = try editable(paragraph)
            content.format(range, try look([change], at: place))
            replace(place, with: [.element(content.rebuilt())])
        }
    }

    /// 把几种改动合成一个「旧格式 → 新格式」。
    private func look(_ changes: [RichChange], at place: Place) throws -> (MarkupElement?) -> MarkupElement? {
        guard let scene = scene(for: place), let names = SlideNames(scene.root) else { throw EditError.unsupportedPlace }
        let base = scene.base(for: place.textShape, level: SlideScene.level(of: place.element))
        return { look in changes.reduce(look) { Self.apply($1, to: $0, base: base, names: names) } }
    }

    private static func apply(_ change: RichChange, to look: MarkupElement?, base: SlideTextLook, names: SlideNames) -> MarkupElement? {
        var result = look ?? names.a("rPr")
        func fonts(_ font: String) { for name in ["latin", "ea", "cs"] { result = result.replacingProperty(name, with: names.a(name, [("typeface", font)]), order: SlideOrder.run) } }
        switch change {
        // 样式本来就是这样的，不用再写一遍；样式相反的，明写出来。
        case .bold(let on): result = result.setting("b", on == base.bold ? nil : on ? "1" : "0")
        case .italic(let on): result = result.setting("i", on == base.italic ? nil : on ? "1" : "0")
        case .underline(let on): result = result.setting("u", on == base.underline ? nil : on ? "sng" : "none")
        case .strike(let on): result = result.setting("strike", on == base.strike ? nil : on ? "sngStrike" : "noStrike")
        case .superscript(let on): result = result.setting("baseline", on ? "30000" : nil)
        case .subscripted(let on): result = result.setting("baseline", on ? "-25000" : nil)
        case .color(let hex):
            result = result.without(Set(SlideOrder.fills))
            if let hex { result = result.replacingProperty("solidFill", with: names.a("solidFill", [], [names.color(hex)]), order: SlideOrder.run) }
        case .highlight(let name):
            let hex = name.flatMap { RichText.highlights[$0] }.map { String($0.dropFirst()) }
            result = result.replacingProperty("highlight", with: hex.map { names.a("highlight", [], [names.color($0)]) }, order: SlideOrder.run)
        case .size(let points): result = result.setting("sz", String(Int((min(4_000, max(1, points)) * 100).rounded())))
        case .font(let font): fonts(font)
        case .plain:
            // 语言、链接留着，别的都清掉。
            result = result.with(attributes: result.attributes.filter { ["lang", "altLang", "noProof"].contains($0.name) })
                .with(children: result.children.filter { ["hlinkClick", "hlinkMouseOver"].contains($0.element?.local ?? "") })
        }
        return result.children.isEmpty && result.attributes.isEmpty ? nil : result
    }

    // MARK: - 段落的格式

    private mutating func changeProperties(in selection: RichSelection, _ change: (MarkupElement, SlideParagraphLook, SlideNames) -> MarkupElement) throws {
        for (paragraph, _) in try spans(of: selection) {
            let (place, content) = try editable(paragraph)
            guard let scene = scene(for: place), let names = SlideNames(scene.root) else { continue }
            let own = content.properties ?? names.a("pPr")
            // 自己什么都没写时会是什么样，只留着级别。
            let bare = names.a("p", [], [names.a("pPr", [("lvl", own["lvl"] ?? "0")])])
            let new = change(own, scene.paragraphLook(for: place.textShape, paragraph: bare), names)
            replace(place, with: [.element(content.rebuilt(properties: .some(new.children.isEmpty && new.attributes.isEmpty ? nil : new)))])
        }
    }

    public mutating func align(_ selection: RichSelection, _ alignment: String) throws {
        let value = ["left": "l", "center": "ctr", "right": "r", "both": "just"][alignment] ?? "l"
        try changeProperties(in: selection) { own, inherited, _ in own.setting("algn", inherited.align == value ? nil : value) }
    }

    func listKind(at place: Place) -> RichList? {
        guard let scene = scene(for: place) else { return nil }
        return switch scene.paragraphLook(for: place.textShape, paragraph: place.element).bullet {
        case .none: nil
        case .character, .picture: .bullet
        case .number: .numbered
        }
    }

    public mutating func setList(_ kind: RichList?, in selection: RichSelection) throws {
        try changeProperties(in: selection) { own, inherited, names in
            let level = own.integer("lvl", 0...8) ?? 0
            var result = own.without(Set(SlideOrder.bullets)).without(attributes: ["marL", "indent"])
            func set(_ bullet: MarkupElement, _ font: String?, hanging: Int) {
                if let font { result = result.replacingProperty("buFont", with: names.a("buFont", [("typeface", font)]), order: SlideOrder.paragraph) }
                result = result.replacingProperty(bullet.local, with: bullet, order: SlideOrder.paragraph)
                // 版式给这一级留了悬挂缩进的，照它的。
                if inherited.indent >= 0 { result = result.setting("marL", String(level * 457_200 + hanging)).setting("indent", String(-hanging)) }
            }
            switch kind {
            case nil:
                guard inherited.bullet != .none else { break }
                result = result.replacingProperty("buNone", with: names.a("buNone"), order: SlideOrder.paragraph)
                    .setting("marL", String(level * 457_200)).setting("indent", "0")
            case .bullet:
                if case .character = inherited.bullet { break }
                set(names.a("buChar", [("char", "•")]), "Arial", hanging: 285_750)
            case .numbered: set(names.a("buAutoNum", [("type", "arabicPeriod")]), "+mj-lt", hanging: 342_900)
            }
            return result
        }
    }

    /// 换级别。自己写了缩进的跟着挪。
    public mutating func indent(_ selection: RichSelection, by steps: Int) throws {
        try changeProperties(in: selection) { own, _, _ in
            let old = own.integer("lvl", 0...8) ?? 0, level = min(8, max(0, old + steps))
            let result = own.setting("lvl", level == 0 ? nil : String(level))
            guard let margin = own.integer("marL", 0...51_206_400) else { return result }
            return result.setting("marL", String(max(0, margin + (level - old) * 457_200)))
        }
    }

    public mutating func setLink(_ link: String?, in selection: RichSelection) throws {
        if let link, !RichText.isWebLink(link) { throw EditError.unsupportedPlace }
        for (paragraph, range) in try spans(of: selection) {
            var (place, content) = try editable(paragraph)
            guard let names = SlideNames(draft.root(place.part)) else { continue }
            let target = try link.map { try draft.connect(place.part, to: $0, type: "hyperlink", external: true) }
            content.format(range) { look in
                let new = target.map { MarkupElement(names.drawing + "hlinkClick", .drawing, [names.r("id", $0)]) }
                let result = (look ?? names.a("rPr")).replacingProperty("hlinkClick", with: new, order: SlideOrder.run)
                return result.children.isEmpty && result.attributes.isEmpty ? nil : result
            }
            replace(place, with: [.element(content.rebuilt())])
        }
    }

    // MARK: - 粘贴、成块地加

    /// 一段新内容。`own` 是照着抄的段落属性，`look` 是字的样子。
    private mutating func paragraph(_ kind: RichBlock.Kind, _ runs: [RichRun], own: MarkupElement?, look: MarkupElement?, part: String, names: SlideNames) throws -> SlideParagraph {
        var content = SlideParagraph(names.a("p", [], own.map { [$0] } ?? []), names: names)
        content.setEnd(look)
        for run in runs where !run.text.isEmpty {
            var own = look
            let link = try run.link.flatMap { RichText.isWebLink($0) ? try draft.connect(part, to: $0, type: "hyperlink", external: true) : nil }
            var isHeading = false
            if case .heading = kind { isHeading = true }
            if run.bold || isHeading { own = (own ?? names.a("rPr")).setting("b", "1") }
            if run.italic { own = (own ?? names.a("rPr")).setting("i", "1") }
            if run.underline { own = (own ?? names.a("rPr")).setting("u", "sng") }
            if run.strike { own = (own ?? names.a("rPr")).setting("strike", "sngStrike") }
            if run.code { for name in ["latin", "cs"] { own = (own ?? names.a("rPr")).replacingProperty(name, with: names.a(name, [("typeface", "Courier New")]), order: SlideOrder.run) } }
            if let link { own = (own ?? names.a("rPr")).replacingProperty("hlinkClick", with: MarkupElement(names.drawing + "hlinkClick", .drawing, [names.r("id", link)]), order: SlideOrder.run) }
            content.append(run.text, look: own)
        }
        return content
    }

    /// 在这一段后面加几段。表格放不进文本框，一行变一段，格子用制表符隔开。
    mutating func insertParagraphs(_ blocks: [RichBlock], after anchor: Int) throws -> [Int] {
        let (place, content) = try editable(anchor)
        guard let names = SlideNames(draft.root(place.part)) else { throw EditError.unsupportedPlace }
        let look = content.commonLook
        let isListed = listKind(at: place)
        var new: [(MarkupElement, RichBlock.Kind)] = []
        for block in blocks {
            switch block {
            case .paragraph(let kind, let runs):
                new.append((try paragraph(kind, runs, own: content.properties, look: look, part: place.part, names: names).rebuiltAsNew(properties: content.properties), kind))
            case .table(let rows, _):
                for row in rows {
                    let runs = row.enumerated().flatMap { ($0 > 0 ? [RichRun("\t")] : []) + $1 }
                    new.append((try paragraph(.body, runs, own: content.properties, look: look, part: place.part, names: names).rebuiltAsNew(properties: content.properties), .body))
                }
            case .pageBreak: continue
            }
        }
        guard let place = self.place(of: anchor) else { throw EditError.missingParagraph }
        replace(place, with: [.element(place.element)] + new.map { .element($0.0) })
        for (element, kind) in new { try setKind(kind, of: element.id, wasListed: isListed) }
        return new.map(\.0.id)
    }

    /// 是不是列表、第几级。
    mutating func setKind(_ kind: RichBlock.Kind, of paragraph: Int, wasListed: RichList?) throws {
        let whole = RichSelection(at: RichPoint(paragraph: paragraph, offset: 0))
        func moveTo(_ level: Int, _ file: inout SlideFile) throws {
            let now = file.place(of: paragraph)?.element.find("pPr")?.integer("lvl", 0...8) ?? 0
            if now != level { try file.indent(whole, by: level - now) }
        }
        switch kind {
        case .bullet(let level):
            try moveTo(min(8, max(0, level)), &self)
            if wasListed != .bullet { try setList(.bullet, in: whole) }
        case .numbered(let level):
            try moveTo(min(8, max(0, level)), &self)
            if wasListed != .numbered { try setList(.numbered, in: whole) }
        case .body, .quote, .heading: break
        }
    }

    public mutating func insert(_ blocks: [RichBlock], in selection: RichSelection) throws -> RichPoint {
        if blocks.count == 1, case .paragraph(.body, let runs) = blocks[0] {
            var point = try delete(selection)
            for run in runs {
                var changes: [RichChange] = []
                if run.bold { changes.append(.bold(true)) }
                if run.italic { changes.append(.italic(true)) }
                if run.underline { changes.append(.underline(true)) }
                if run.strike { changes.append(.strike(true)) }
                let end = try replaceText(in: RichSelection(at: point), with: run.text, changes: changes)
                if let link = run.link { try setLink(link, in: RichSelection(start: point, end: end)) }
                point = end
            }
            return point
        }
        let point = try delete(selection)
        let tail = try insertBreak(in: RichSelection(at: point))
        // 光标在段首时 insertBreak 把空段落放在上面，原来那一段不动。
        var anchor = point.paragraph
        if tail.paragraph == point.paragraph, let place = place(of: point.paragraph) {
            let siblings = Self.paragraphs(in: place.parent)
            guard let index = siblings.firstIndex(where: { $0.id == point.paragraph }), index > 0 else { throw EditError.unsupportedPlace }
            anchor = siblings[index - 1].id
        }
        let new = try insertParagraphs(blocks, after: anchor)
        guard let last = new.last else { return tail }
        // 拆出来的空段落用不着了。
        if text(of: anchor)?.isEmpty == true { try deleteBlocks([anchor]) }
        if tail.paragraph != point.paragraph, text(of: tail.paragraph)?.isEmpty == true { try deleteBlocks([tail.paragraph]) }
        return RichPoint(paragraph: last, offset: text(of: last)?.utf16.count ?? 0)
    }

    /// 粘贴纯文字：一行一段。
    public mutating func insert(lines text: String, in selection: RichSelection) throws -> RichPoint {
        var point = selection
        for (index, line) in RichText.cleaned(text).split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if index > 0 { point = RichSelection(at: try insertBreak(in: point)) }
            point = RichSelection(at: try replaceText(in: point, with: String(line)))
        }
        return point.start
    }

    /// 一段换成新的内容。字的样子、项目符号都照旧；有好几块的，多出来的加在后面。
    @discardableResult
    public mutating func replaceParagraph(_ id: Int, with blocks: [RichBlock]) throws -> [Int] {
        let (place, content) = try editable(id)
        guard case .paragraph(let kind, let runs)? = blocks.first, let names = SlideNames(draft.root(place.part)) else { throw EditError.unsupportedPlace }
        let isListed = listKind(at: place)
        let new = try paragraph(isTitle(place) ? .body : kind, runs, own: content.properties, look: content.commonLook, part: place.part, names: names)
        var next = content
        next.delete(0..<content.length)
        next.append(new)
        guard let place = self.place(of: id) else { throw EditError.missingParagraph }
        replace(place, with: [.element(next.rebuilt())])
        try setKind(kind, of: id, wasListed: isListed)
        return [id] + (blocks.count > 1 ? try insertParagraphs(Array(blocks.dropFirst()), after: id) : [])
    }

    private func isTitle(_ place: Place) -> Bool { place.shape.flatMap(Self.placeholder).map { ["title", "ctrTitle"].contains($0.type) } ?? false }

    // MARK: - 状态

    public func format(at selection: RichSelection, pending: [RichChange]) -> RichFormat? {
        guard let spans = try? spans(of: selection), let first = spans.first, let place = place(of: first.paragraph), let scene = scene(for: place), let names = SlideNames(scene.root) else { return nil }
        var state = RichFormat()
        let look = scene.paragraphLook(for: place.textShape, paragraph: place.element)
        state.align = ["ctr": "center", "r": "right", "just": "both", "dist": "both", "justLow": "both"][look.align] ?? "left"
        state.list = listKind(at: place)
        state.isInTable = cells(around: first.paragraph) != nil
        state.hasSelection = !selection.isCollapsed
        var looks: [SlideTextLook] = []
        for span in spans.prefix(200) {
            guard let paragraph = self.place(of: span.paragraph) else { continue }
            let content = SlideParagraph(paragraph.element, names: names)
            let base = scene.base(for: place.textShape, level: SlideScene.level(of: paragraph.element))
            if selection.isCollapsed {
                var own = content.look(at: span.range.lowerBound)
                if !pending.isEmpty, let change = try? self.look(pending, at: paragraph) { own = change(own) }
                looks.append(scene.look(base, run: own))
                state.link = own?.find("hlinkClick")?.attribute("id", .relationships).flatMap { id in draft.relationships(of: place.part).first { $0.id == id && $0.isExternal }?.target }
            } else {
                looks += content.looks(in: span.range).map { scene.look(base, run: $0) }
                if state.link == nil {
                    state.link = content.looks(in: span.range).lazy.compactMap { $0?.find("hlinkClick")?.attribute("id", .relationships) }.first
                        .flatMap { id in draft.relationships(of: place.part).first { $0.id == id && $0.isExternal }?.target }
                }
            }
        }
        guard let one = looks.first else { return state }
        state.bold = looks.allSatisfy(\.bold)
        state.italic = looks.allSatisfy(\.italic)
        state.underline = looks.allSatisfy(\.underline)
        state.strike = looks.allSatisfy(\.strike)
        state.size = looks.allSatisfy { $0.size == one.size } ? one.size : nil
        state.font = one.latin ?? one.eastAsian
        return state
    }
}

extension SlideParagraph {
    static func characterLength(in text: String, at offset: Int) -> Int {
        guard let index = String.Index(utf16Offset: offset, in: text).samePosition(in: text), index < text.endIndex else { return 1 }
        return text[index].utf16.count
    }

    /// 这一段里用得最多的样子。新写进来的字照着它，去掉只属于原来那几个字的：链接、突出显示、下划线、删除线、上下标。
    var commonLook: MarkupElement? {
        var counts: [String: (length: Int, look: MarkupElement?)] = [:]
        for item in items where item.kind == .text { counts[item.look?.xml ?? "", default: (0, item.look)].length += item.length }
        let look = counts.values.max { $0.length < $1.length }?.look ?? end.map { MarkupElement($0.name.replacingOccurrences(of: "endParaRPr", with: "rPr"), .drawing, $0.attributes, $0.children) }
        let plain = look?.without(["hlinkClick", "hlinkMouseOver", "highlight"]).without(attributes: ["u", "strike", "baseline"])
        return plain.flatMap { $0.children.isEmpty && $0.attributes.isEmpty ? nil : $0 }
    }
}
