import SkyOPC
import SkyRichText

/// 改完以后页面上换哪几块：先比有哪几页，再比变了的那一页里有哪几个形状，再比变了的文本框里有哪几段。
extension SlidePage {
    public func update(from old: SlidePage) -> PageUpdate {
        var update = PageUpdate()
        guard let before = old.file.draft.root(old.file.main), let after = file.draft.root(file.main), before.id == after.id, old.file.size == file.size,
              sharedParts(of: old) else { return .everything }
        let was = old.file.slides, now = file.slides
        func root(_ file: SlideFile, _ slide: SlideFile.Slide) -> MarkupElement? { file.draft.root(slide.part) }
        if was.map(\.id) == now.map(\.id) {
            for (index, slide) in now.enumerated() {
                let (one, two) = (root(old.file, was[index]), root(file, slide))
                let (notesBefore, notesAfter) = (old.file.notes(of: slide.part), file.notes(of: slide.part))
                if was[index].isHidden != slide.isHidden || notesBefore != notesAfter || !compare(one, two, slide: slide, into: &update) {
                    update.patches.append(.init(container: Self.deck, after: index > 0 ? now[index - 1].id : nil, remove: [slide.id], html: self.slide(slide)))
                    continue
                }
                if let notesAfter, let first = old.file.notesBody(notesAfter), let second = file.notesBody(notesAfter), first !== second, let scene = SlideScene(file, part: notesAfter) {
                    compareText(first, second, shape: nil, scene: scene, oldScene: SlideScene(old.file, part: notesAfter), fit: Fit(), plain: true, into: &update)
                }
            }
            return update
        }
        // 加了、删了、挪了几页：前后没变的留着，中间的换掉。页码由网页自己数，不用管后面的。
        var first = 0
        while first < was.count, first < now.count, was[first].id == now[first].id { first += 1 }
        var last = 0
        while last < was.count - first, last < now.count - first, was[was.count - 1 - last].id == now[now.count - 1 - last].id { last += 1 }
        // 留着的那几页要是内容也变了（删一页会清掉别的页上连到它的链接），就整个重画。
        let kept = Array(was[..<first]) + was[(was.count - last)...]
        guard kept.allSatisfy({ slide in
            let (one, two) = (old.file.notes(of: slide.part), file.notes(of: slide.part))
            return root(old.file, slide) === root(file, slide) && one == two && one.map { old.file.draft.root($0) === file.draft.root($0) } ?? true
                && slide.isHidden == now.first { $0.id == slide.id }?.isHidden
        }) else { return .everything }
        update.patches.append(.init(container: Self.deck, after: first > 0 ? now[first - 1].id : nil, remove: was[first..<(was.count - last)].map(\.id), html: now[first..<(now.count - last)].map(slide).joined()))
        return update
    }

    /// 版式、母版、主题都没动过。
    private func sharedParts(of old: SlidePage) -> Bool {
        file.draft.changedParts.union(old.file.draft.changedParts).allSatisfy { part in
            ["/slideLayouts/", "/slideMasters/", "/theme/"].allSatisfy { !part.contains($0) } || old.file.draft.root(part) == nil || old.file.draft.root(part) === file.draft.root(part)
        }
    }

    /// 返回 false：说不清哪里变了，这一页整个重画。
    private func compare(_ old: MarkupElement?, _ new: MarkupElement?, slide: SlideFile.Slide, into update: inout PageUpdate) -> Bool {
        guard let old, let new else { return false }
        guard old !== new else { return true }
        guard let before = SlideScene.tree(old), let after = SlideScene.tree(new), before.id == after.id, old.find("cSld")?.find("bg") === new.find("cSld")?.find("bg"),
              old["showMasterSp"] == new["showMasterSp"], let scene = SlideScene(file, part: slide.part) else { return false }
        let was = SlideFile.shapes(in: before), now = SlideFile.shapes(in: after)
        func patch(_ removed: ArraySlice<MarkupElement>, _ added: ArraySlice<MarkupElement>, at index: Int) {
            update.patches.append(.init(container: after.id, after: index > 0 ? now[index - 1].id : nil, remove: removed.map(\.id), html: added.map { shape($0, scene: scene) }.joined()))
        }
        guard was.map(\.id) == now.map(\.id) else {
            var first = 0
            while first < was.count, first < now.count, was[first] === now[first] { first += 1 }
            var last = 0
            while last < was.count - first, last < now.count - first, was[was.count - 1 - last] === now[now.count - 1 - last] { last += 1 }
            patch(was[first..<(was.count - last)], now[first..<(now.count - last)], at: first)
            return true
        }
        for (index, shape) in now.enumerated() where was[index] !== shape {
            // 只有里面的字变了：换那几段。别的（位置、填充、表格）换整个形状。
            if shape.local == "sp", let first = was[index].find("txBody"), let second = shape.find("txBody"), first.id == second.id,
               zip(was[index].elements, shape.elements).allSatisfy({ $0 === $1 || $1 === second }), first.find("bodyPr") === second.find("bodyPr"), first.find("lstStyle") === second.find("lstStyle") {
                compareText(first, second, shape: shape, scene: scene, oldScene: nil, fit: fit(of: shape, scene: scene), plain: false, into: &update)
            } else {
                patch(was[index...index], now[index...index], at: index)
            }
        }
        return true
    }

    private func compareText(_ old: MarkupElement, _ new: MarkupElement, shape: MarkupElement?, scene: SlideScene, oldScene: SlideScene?, fit: Fit, plain: Bool, into update: inout PageUpdate) {
        let before = Self.paragraphs(in: old), after = Self.paragraphs(in: new)
        let markers = Self.markers(in: new, shape: shape, scene: scene), was = Self.markers(in: old, shape: shape, scene: oldScene ?? scene)
        func patch(_ removed: ArraySlice<MarkupElement>, _ added: ArraySlice<MarkupElement>, at index: Int) {
            let html = added.map { paragraph($0, marker: markers[$0.id], shape: shape, scene: scene, fit: fit, plain: plain, isDark: false) }.joined()
            update.patches.append(.init(container: new.id, after: index > 0 ? after[index - 1].id : nil, remove: removed.map(\.id), html: html))
        }
        if before.map(\.id) == after.map(\.id) {
            for index in after.indices where before[index] !== after[index] { patch(before[index...index], after[index...index], at: index) }
        } else {
            var first = 0
            while first < before.count, first < after.count, before[first] === after[first] { first += 1 }
            var last = 0
            while last < before.count - first, last < after.count - first, before[before.count - 1 - last] === after[after.count - 1 - last] { last += 1 }
            patch(before[first..<(before.count - last)], after[first..<(after.count - last)], at: first)
        }
        let drawn = Set(update.patches.flatMap(\.remove))
        for paragraph in after where was[paragraph.id] != markers[paragraph.id] && !drawn.contains(paragraph.id) && before.contains(where: { $0.id == paragraph.id }) {
            update.markers[paragraph.id] = markers[paragraph.id] ?? ""
        }
    }

    // MARK: - 单独一段

    private struct Drawn {
        let place: SlideFile.Place
        let scene: SlideScene
        let shape: MarkupElement?
        let fit: Fit
        let isPlain: Bool
    }

    private func drawn(_ paragraph: Int) -> Drawn? {
        guard let place = file.place(of: paragraph), SlideFile.isParagraph(place.element), let scene = SlideScene(file, part: place.part) else { return nil }
        let isNotes = !file.slides.contains { $0.part == place.part }
        return Drawn(place: place, scene: scene, shape: isNotes ? nil : place.textShape, fit: isNotes ? Fit() : place.textShape.map { fit(of: $0, scene: scene) } ?? Fit(), isPlain: isNotes)
    }

    public func redraw(_ paragraph: Int) -> PageUpdate {
        guard let drawn = drawn(paragraph), let html = html(drawn) else { return .everything }
        let siblings = Self.paragraphs(in: drawn.place.parent)
        let index = siblings.firstIndex { $0.id == paragraph } ?? 0
        var update = PageUpdate()
        update.patches = [.init(container: drawn.place.parent.id, after: index > 0 ? siblings[index - 1].id : nil, remove: [paragraph], html: html)]
        return update
    }

    private func html(_ drawn: Drawn) -> String? {
        // 表头那一行的字是反白的，由整张表来画。
        guard drawn.place.shape?.local != "graphicFrame" else { return nil }
        let markers = Self.markers(in: drawn.place.parent, shape: drawn.shape, scene: drawn.scene)
        return self.paragraph(drawn.place.element, marker: markers[drawn.place.element.id], shape: drawn.shape, scene: drawn.scene, fit: drawn.fit, plain: drawn.isPlain, isDark: false)
    }

    public func tidied(_ paragraph: Int) -> String? { drawn(paragraph).flatMap(html) }

    public func marker(of paragraph: Int) -> String? {
        drawn(paragraph).flatMap { Self.markers(in: $0.place.parent, shape: $0.shape, scene: $0.scene)[paragraph] }
    }

    /// 段落就是它自己；形状、表格、图片是那个形状；一页是那一页。
    public func shownBlock(of element: Int) -> Int? {
        if file.slides.contains(where: { $0.id == element }) { return element }
        guard let place = file.place(of: element) else { return nil }
        if let paragraph = place.path.first(where: SlideFile.isParagraph), place.shape?.local != "graphicFrame" { return paragraph.id }
        return place.shape?.id ?? file.slides.first { $0.part == place.part }?.id
    }

    public func spanLengths(of paragraph: Int) -> [Int] {
        guard let drawn = drawn(paragraph), let names = SlideNames(drawn.scene.root) else { return [] }
        var result: [Int] = []
        var last: (look: SlideTextLook, link: String?)?
        let base = drawn.scene.base(for: drawn.shape, level: SlideScene.level(of: drawn.place.element))
        for item in SlideParagraph(drawn.place.element, names: names).items where item.length > 0 {
            guard item.kind != .object else { last = nil; continue }
            let look = drawn.scene.look(base, run: item.look), link = item.look?.find("hlinkClick")?.attribute("id", .relationships)
            if let previous = last, previous.look == look, previous.link == link { result[result.count - 1] += item.length } else { result.append(item.length) }
            last = (look, link)
        }
        return result
    }
}
