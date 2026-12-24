import SkyOPC

/// 改完以后页面上要换掉哪几块。两份文档共用没动过的元素，比是不是同一个对象就知道哪里变了：
/// 打字、撤销、AI 改稿走的都是这一条路。
public struct WordPageUpdate: Sendable {
    public struct Patch: Equatable, Sendable {
        /// 哪一层里（`data-c`）。
        public let container: Int
        /// 接在哪一块（`data-k`）后面，nil 是最前面。
        public let after: Int?
        public let remove: [Int]
        public let html: String
    }

    public var patches: [Patch] = []
    /// 编号变了的段落；空字符串是不再有编号。
    public var markers: [Int: String] = [:]
    /// 改得牵一发动全身（脚注重新编号）：整页重画。
    public var redrawsAll = false

    public var isEmpty: Bool { patches.isEmpty && markers.isEmpty && !redrawsAll }
}

extension WordPage {
    public func update(from old: WordPage) -> WordPageUpdate {
        var update = WordPageUpdate()
        guard notes == old.notes, file.stories == old.file.stories else {
            update.redrawsAll = true
            return update
        }
        for story in file.stories {
            guard let before = old.file.trees[story.part]?.root, let after = file.trees[story.part]?.root, before !== after else { continue }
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

    private func compare(_ old: MarkupElement, _ new: MarkupElement, part: String, into update: inout WordPageUpdate) {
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

    /// 一段画出来时每个 `data-r` 里有几个字。界面自己先把字打上去了，拿它和这个对一下，对不上（字落进了不该进的那段格式里）才重画。
    func spanLengths(of paragraph: Int) -> [Int] {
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
