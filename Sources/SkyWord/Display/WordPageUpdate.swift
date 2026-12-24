import SkyOPC

extension WordPage {
    public func update(from old: WordPage) -> PageUpdate {
        var update = PageUpdate()
        guard notes == old.notes, file.stories == old.file.stories else {
            update.redrawsAll = true
            return update
        }
        for story in file.stories {
            guard let before = old.file.draft.root(story.part), let after = file.draft.root(story.part), before !== after else { continue }
            // 不是从那一版改出来的（恢复了历史版本、重新载入）：元素全是新编号，页面上一块也对不上。
            guard before.id == after.id else {
                update.redrawsAll = true
                return update
            }
            let pairs: [(MarkupElement, MarkupElement)]
            switch story.kind {
            case .body: pairs = before.child("body").flatMap { old in after.child("body").map { [(old, $0)] } } ?? []
            case .header, .footer: pairs = [(before, after)]
            case .footnotes, .endnotes:
                let known = Dictionary(before.elements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                pairs = after.elements.compactMap { note in known[note.id].map { ($0, note) } }
            }
            for (before, after) in pairs where before !== after { compare(before, after, part: story.part, into: &update) }
        }
        let drawn = Set(update.patches.flatMap(\.remove))
        for (id, marker) in allMarkers where old.allMarkers[id] != marker && !drawn.contains(id) && old.isShown(id) { update.markers[id] = marker }
        for id in old.allMarkers.keys where allMarkers[id] == nil && !drawn.contains(id) { update.markers[id] = "" }
        return update
    }

    private func isShown(_ paragraph: Int) -> Bool { file.place(of: paragraph) != nil }

    private func compare(_ old: MarkupElement, _ new: MarkupElement, part: String, into update: inout PageUpdate) {
        let before = Self.shownBlocks(in: old), after = Self.shownBlocks(in: new)
        func patch(_ removed: ArraySlice<MarkupElement>, _ added: ArraySlice<MarkupElement>, at index: Int) {
            update.patches.append(.init(container: new.id, after: index > 0 ? after[index - 1].id : nil, remove: removed.map(\.id),
                                        html: added.map { block($0, part: part) }.joined()))
        }
        if before.count == after.count, zip(before, after).allSatisfy({ $0.id == $1.id }) {
            // 段落没多没少：只换变了的那几块。
            for index in after.indices where before[index] !== after[index] { patch(before[index...index], after[index...index], at: index) }
            return
        }
        var first = 0
        while first < before.count, first < after.count, before[first] === after[first] { first += 1 }
        var last = 0
        while last < before.count - first, last < after.count - first, before[before.count - 1 - last] === after[after.count - 1 - last] { last += 1 }
        patch(before[first..<(before.count - last)], after[first..<(after.count - last)], at: first)
    }

    public func redraw(_ paragraph: Int) -> PageUpdate {
        // 段落在表格里时，页面上整张表是一块。
        guard let place = file.place(of: paragraph), let index = place.path.firstIndex(where: { $0.isTable || $0.isParagraph }), index > 0 else { return .everything }
        let shown = place.path[index]
        guard let container = place.path[..<index].last(where: { ["body", "hdr", "ftr", "footnote", "endnote", "tc"].contains($0.local) }) else { return .everything }
        let blocks = Self.shownBlocks(in: container)
        let position = blocks.firstIndex { $0.id == shown.id } ?? 0
        var update = PageUpdate()
        update.patches = [.init(container: container.id, after: position > 0 ? blocks[position - 1].id : nil, remove: [shown.id], html: block(shown, part: place.part))]
        return update
    }

    public func tidied(_ paragraph: Int) -> String? {
        guard let place = file.place(of: paragraph) else { return nil }
        let root = place.path.first { $0.local == "body" } ?? place.path[0]
        return root.id == place.parent.id ? block(place.element, part: place.part) : nil
    }

    /// 图片画在它所在的那一段里。
    public func shownBlock(of element: Int) -> Int? {
        if let place = file.place(of: element) { return place.path.first { $0.isTable || $0.isParagraph }?.id }
        for story in file.stories {
            if let path = file.draft.root(story.part)?.path(to: element) { return path.first { $0.isTable || $0.isParagraph }?.id }
        }
        return nil
    }

    public func spanLengths(of paragraph: Int) -> [Int] {
        guard let place = file.place(of: paragraph), let names = file.names(in: place.part) else { return [] }
        let content = WordParagraph(place.element, names: names)
        let base = sheet.base(paragraphStyle: content.properties?.child("pStyle")?["val"])
        var result: [Int] = []
        var last: (look: WordTextLook, link: MarkupElement?, inserted: Bool)?
        for item in content.items where item.length > 0 {
            guard item.kind == .text else { last = nil; continue }
            let look = sheet.look(base, run: item.run?.child("rPr"))
            let link = item.chain.first { $0.namespace == .word && $0.local == "hyperlink" }
            let inserted = item.chain.contains { $0.local == "ins" }
            if let previous = last, previous.look == look, previous.link === link, previous.inserted == inserted { result[result.count - 1] += item.length }
            else { result.append(item.length) }
            last = (look, link, inserted)
        }
        return result
    }
}
