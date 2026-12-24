import SkyOPC

extension WordFile {
    /// 选中的字、光标所在的段落是什么样。一部分粗一部分不粗的，算不粗。
    public func format(at selection: RichSelection, pending: [RichChange]) -> RichFormat? {
        guard let spans = try? spans(of: selection), let first = spans.first, let names = names(in: first.part) else { return nil }
        var state = RichFormat()
        let properties = first.paragraph.child("pPr")
        let style = properties?.child("pStyle")?["val"] ?? styleSheet.defaultParagraph ?? ""
        state.style = style
        state.styleName = styleSheet.styles[style]?.name ?? ""
        state.heading = styleSheet.headingLevel(properties)
        state.align = Self.plainAlignment(styleSheet.look(paragraph: properties, level: listIndent).align)
        state.list = listKind(properties)
        state.isInTable = isInTable(first.paragraph.id)
        state.hasSelection = !selection.isCollapsed
        var looks: [WordTextLook] = []
        for span in spans.prefix(200) {
            let content = WordParagraph(span.paragraph, names: names)
            let base = styleSheet.base(paragraphStyle: span.paragraph.child("pPr")?.child("pStyle")?["val"])
            if selection.isCollapsed {
                var own = content.look(at: span.range.lowerBound)
                if !pending.isEmpty, let place = place(of: span.paragraph.id) { own = look(pending, in: place)?(own) }
                looks.append(styleSheet.look(base, run: own))
            } else {
                looks += content.looks(in: span.range).map { styleSheet.look(base, run: $0) }
            }
        }
        guard let one = looks.first else { return state }
        state.bold = looks.allSatisfy(\.bold)
        state.italic = looks.allSatisfy(\.italic)
        state.underline = looks.allSatisfy { $0.underline != nil }
        state.strike = looks.allSatisfy(\.strike)
        state.size = looks.allSatisfy { $0.size == one.size } ? one.size : nil
        state.color = looks.allSatisfy { $0.color == one.color } ? one.color : nil
        state.font = one.eastAsian != nil && first.paragraph.child("r") != nil ? one.latin ?? one.eastAsian : one.latin
        if let start = spans.first {
            let content = WordParagraph(start.paragraph, names: names)
            state.link = content.link(at: start.range.lowerBound).flatMap { link in
                link.attribute("id", .relationships).flatMap { id in draft.relationships(of: start.part).first { $0.id == id }?.target }
            }
        }
        return state
    }

    /// 段落样式里给用户挑的几种：正文、标题、各级标题、引用。只列文档里有的，标题样式没有也能加。
    public var styleChoices: [(id: String, name: String)] {
        var result: [(String, String)] = []
        if let normal = styleSheet.defaultParagraph.flatMap({ styleSheet.styles[$0] }) { result.append((normal.id, normal.name)) }
        for name in ["Title", "Subtitle", "heading 1", "heading 2", "heading 3", "heading 4", "Quote", "Intense Quote", "caption"] {
            if let style = styleSheet.style(named: name) { result.append((style.id, style.name)) }
        }
        return result
    }
}

extension WordParagraph {
    /// 光标所在（或者选区开头）的链接。
    func link(at offset: Int) -> MarkupElement? {
        var start = 0
        for item in items {
            let end = start + item.length
            if item.length > 0, offset >= start, offset < end {
                return item.chain.first { $0.namespace == .word && $0.local == "hyperlink" }
            }
            start = end
        }
        return nil
    }
}
