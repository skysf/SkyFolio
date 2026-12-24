import Foundation
import SkyDocs
import SkyOPC

/// 形状：挪、改大小、删、复制、加新的。
extension SlideFile {
    /// 找到一个形状。`outer` 是它在那一层里占的那一格：外面套着 `mc:AlternateContent` 的，连套子一起删、一起挪前后。
    func shapePlace(_ id: Int) throws -> (place: Place, outer: Place) {
        if let lock { throw EditError.locked(lock.message) }
        guard let place = place(of: id), Self.isShape(place.element) else { throw EditError.missingParagraph }
        let index = place.path.dropLast().lastIndex { $0.namespace == .presentation && ["spTree", "grpSp"].contains($0.local) } ?? place.path.count - 2
        let outer = Place(part: place.part, path: Array(place.path[...(index + 1)]))
        // 一支里装着好几个形状的，对不上另一支里哪个是哪个：只动一个会连累别的，不做。
        if outer.element !== place.element, Self.branches(of: outer.element).contains(where: { $0.count > 1 }) { throw EditError.unsupportedPlace }
        return (place, outer)
    }

    /// `mc:AlternateContent` 每一支里的形状。
    private static func branches(of element: MarkupElement) -> [[MarkupElement]] {
        element.elements.filter { ["Choice", "Fallback"].contains($0.local) }.map { $0.elements.filter(isShape) }
    }

    /// 页面上点中的：在组里的，动的是整个组。
    public func topShape(of element: Int) -> Int? { place(of: element)?.path.first { Self.isShape($0) }?.id }

    /// 装着它的最里面那个形状。
    public func innerShape(of element: Int) -> Int? { place(of: element)?.shape?.id }

    /// 这个编号本身就是一个形状（组里的也算）。
    public func shape(_ element: Int) -> Int? { place(of: element).flatMap { Self.isShape($0.element) ? element : nil } }

    public func frame(of shape: Int) -> SlideFrame? {
        guard let place = place(of: shape), let scene = SlideScene(self, part: place.part) else { return nil }
        return scene.frame(of: place.element)
    }

    /// 新的位置和大小（磅）。没写过位置的占位符从这里起有自己的位置。
    public mutating func setFrame(_ id: Int, _ frame: SlideFrame) throws {
        let (place, outer) = try shapePlace(id)
        // 退路那一支里的同一个形状也挪过去：别的软件看的可能是它。
        if outer.element !== place.element {
            for twin in Self.branches(of: outer.element).flatMap({ $0 }) where twin.id != id { try move(twin.id, to: frame) }
        }
        try move(id, to: frame)
    }

    private mutating func move(_ id: Int, to frame: SlideFrame) throws {
        guard let place = place(of: id), let names = SlideNames(draft.root(place.part)), let old = self.frame(of: id) else { throw EditError.unsupportedPlace }
        func units(_ points: Double) -> String { String(Int((min(10_000, max(-10_000, points)) * 12_700).rounded())) }
        let transform = SlideScene.transform(of: place.element)
        let turn = String(Int((old.rotation * 60_000).rounded()))
        let offset = names.a("off", [("x", units(frame.x)), ("y", units(frame.y))])
        let extent = names.a("ext", [("cx", units(max(0, frame.width))), ("cy", units(max(0, frame.height)))])
        let order = ["off", "ext", "chOff", "chExt"]
        let name = place.element.local == "graphicFrame" ? names.p("xfrm") : names.a("xfrm", old.rotation == 0 ? [] : [("rot", turn)])
        let new = (transform ?? name).replacingProperty("off", with: offset, order: order, in: .drawing).replacingProperty("ext", with: extent, order: order, in: .drawing)
        var shape = place.element
        if let transform {
            shape = shape.replacing(transform.id, with: [.element(new)]) ?? shape
        } else {
            guard let properties = shape.find("spPr") else { throw EditError.unsupportedPlace }
            shape = shape.replacing(properties.id, with: [.element(properties.replacingProperty("xfrm", with: new, order: SlideOrder.shape, in: .drawing))]) ?? shape
        }
        if let table = SlideTable.table(in: shape), old.width > 0, old.height > 0 {
            // 表格的大小是列宽、行高加起来的，外框只是跟着。
            let (wide, tall) = (frame.width / old.width, frame.height / old.height)
            let scaled = table.rewritten { element in
                if element.local == "gridCol", let w = element.integer("w", 0...51_206_400) { return element.setting("w", String(Int(Double(w) * wide))) }
                if element.local == "tr", element.namespace == .drawing, let h = element.integer("h", 0...51_206_400) { return element.setting("h", String(Int(Double(h) * tall))) }
                return element
            }
            if let scaled { shape = shape.replacing(table.id, with: [.element(scaled)]) ?? shape }
        }
        replace(place, with: [.element(shape)])
    }

    // MARK: - 删

    public mutating func deleteShape(_ id: Int) throws {
        let (place, outer) = try shapePlace(id)
        let gone = Set(outer.element.family.compactMap { $0.local == "cNvPr" ? $0["id"] : nil })
        replace(outer, with: [])
        // 动画、连接线里还记着它的编号：不清掉，PowerPoint 打开会要求修复。
        guard let root = draft.root(place.part) else { return }
        let clean = root.rewritten { element in
            if element.local == "stCxn" || element.local == "endCxn", element.namespace == .drawing, gone.contains(element["id"] ?? "") { return nil }
            return element.local == "timing" && element.namespace == .presentation ? Self.timing(element, without: gone) : element
        }
        if let clean { draft.setRoot(clean, of: place.part) }
    }

    /// 动画里提到这些形状的地方都清掉：对它做的动作、靠点它触发的步骤、拿它当条件的，还有指着被清掉那几步的条件。
    private static func timing(_ element: MarkupElement, without gone: Set<String>) -> MarkupElement? {
        guard let kept = pruned(element, gone) else { return nil }
        let steps = Set(kept.family.compactMap { $0.local == "cTn" ? $0["id"] : nil })
        return kept.rewritten { element in
            guard element.namespace == .presentation else { return element }
            if element.local == "cond", let step = element.find("tn")?["val"], !steps.contains(step) { return nil }
            return conditions.contains(element.local) && element.elements.isEmpty ? nil : element
        }
    }

    private static let conditions: Set = ["stCondLst", "endCondLst", "prevCondLst", "nextCondLst"]

    private static func pruned(_ element: MarkupElement, _ gone: Set<String>) -> MarkupElement? {
        func mentions(_ element: MarkupElement) -> Bool { element.family.contains { ["spTgt", "inkTgt"].contains($0.local) && gone.contains($0["spid"] ?? "") } }
        guard element.namespace == .presentation else { return element }
        func inside(_ element: MarkupElement) -> MarkupElement {
            element.with(children: element.children.compactMap { node in node.element.map { pruned($0, gone).map { .element($0) } } ?? node })
        }
        switch element.local {
        // 最里面的一个个动作，和「这个形状有动画」的登记。
        case "set", "anim", "animClr", "animEffect", "animMotion", "animRot", "animScale", "cmd", "audio", "video": return mentions(element) ? nil : element
        case "bldP", "bldDgm", "bldOleChart", "bldGraphic": return gone.contains(element["spid"] ?? "") ? nil : element
        case "cond", "endSync": return mentions(element) ? nil : element
        case let name where conditions.contains(name):
            let kept = inside(element)
            return kept.elements.isEmpty ? nil : kept
        // 靠点那个形状触发的一整步。
        case "cTn" where element.find("stCondLst").map(mentions) == true: return nil
        case "timing", "tnLst", "par", "seq", "excl", "cTn", "childTnLst", "subTnLst", "bldLst":
            // 里面原来有东西、现在空了的，这一层也没了。
            let kept = inside(element)
            let needs = ["timing": "tnLst", "par": "cTn", "seq": "cTn", "excl": "cTn", "cTn": "childTnLst"][element.local]
            if let needs { return element.find(needs) != nil && kept.find(needs) == nil ? nil : kept }
            return kept.elements.isEmpty ? nil : kept
        default: return element
        }
    }

    // MARK: - 加

    /// 一页的形状树，和下一个没用过的形状编号。
    private func canvas(_ slide: Int) throws -> (part: String, tree: MarkupElement, next: Int, names: SlideNames) {
        if let lock { throw EditError.locked(lock.message) }
        guard let part = slides.first(where: { $0.id == slide })?.part, let root = draft.root(part), let tree = SlideScene.tree(root), let names = SlideNames(root) else { throw EditError.missingParagraph }
        return (part, tree, Self.nextShapeID(in: root), names)
    }

    static func nextShapeID(in root: MarkupElement) -> Int {
        let used = root.family.compactMap { $0.local == "cNvPr" ? $0.integer("id", 0...Int(Int32.max)) : nil }
        let next = (used.max() ?? 1) + 1
        if next < Int(Int32.max) { return next }
        let taken = Set(used)
        return (2...).first { !taken.contains($0) }!
    }

    private mutating func add(_ shape: MarkupElement, to canvas: (part: String, tree: MarkupElement, next: Int, names: SlideNames)) {
        guard let root = draft.root(canvas.part) else { return }
        // 扩展信息总在最后。
        let index = canvas.tree.children.firstIndex { $0.element.map { $0.local == "extLst" && $0.namespace == .presentation } == true } ?? canvas.tree.children.count
        var children = canvas.tree.children
        children.insert(.element(shape), at: index)
        if let new = root.replacing(canvas.tree.id, with: [.element(canvas.tree.with(children: children))]) { draft.setRoot(new, of: canvas.part) }
    }

    static func transform(_ frame: SlideFrame, names: SlideNames, isFrame: Bool = false) -> MarkupElement {
        func units(_ points: Double) -> String { String(Int((points * 12_700).rounded())) }
        let content = [names.a("off", [("x", units(frame.x)), ("y", units(frame.y))]), names.a("ext", [("cx", units(frame.width)), ("cy", units(frame.height))])]
        return isFrame ? names.p("xfrm", [], content) : names.a("xfrm", [], content)
    }

    /// 居中放，和已有的别叠得一丝不差。
    private func centered(width: Double, height: Double, on slide: Int) -> SlideFrame {
        var frame = SlideFrame(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
        let taken = slides.first { $0.id == slide }.flatMap { SlideScene(self, part: $0.part) }.map { scene in
            SlideFile.shapes(in: SlideScene.tree(scene.root) ?? scene.root).compactMap { scene.frame(of: $0) }
        } ?? []
        while taken.contains(where: { abs($0.x - frame.x) < 2 && abs($0.y - frame.y) < 2 }), frame.x < size.width - 40, frame.y < size.height - 40 {
            frame.x += 14
            frame.y += 14
        }
        return frame
    }

    /// 一个新文本框，返回里面那一段。
    @discardableResult
    public mutating func addTextBox(to slide: Int, frame: SlideFrame? = nil, blocks: [RichBlock] = []) throws -> Int {
        let canvas = try canvas(slide), names = canvas.names
        let frame = frame ?? centered(width: size.width * 0.4, height: 40, on: slide)
        let paragraph = names.a("p")
        let shape = names.p("sp", [], [
            names.p("nvSpPr", [], [names.p("cNvPr", [("id", String(canvas.next)), ("name", "Text Box \(canvas.next - 1)")]), names.p("cNvSpPr", [("txBox", "1")]), names.p("nvPr")]),
            names.p("spPr", [], [Self.transform(frame, names: names), names.a("prstGeom", [("prst", "rect")], [names.a("avLst")]), names.a("noFill")]),
            names.p("txBody", [], [names.a("bodyPr", [("wrap", "square"), ("rtlCol", "0")], [names.a("spAutoFit")]), names.a("lstStyle"), paragraph]),
        ])
        add(shape, to: canvas)
        if !blocks.isEmpty { try replaceParagraph(paragraph.id, with: blocks) }
        return paragraph.id
    }

    /// 一张图，返回这个形状。
    @discardableResult
    public mutating func addPicture(_ data: Data, description: String, to slide: Int, frame: SlideFrame? = nil) throws -> Int {
        guard let picture = RichPicture(data) else { throw EditError.unsupportedImage }
        let canvas = try canvas(slide), names = canvas.names
        let fitted = picture.fitted(width: Int(size.width * 0.8 * 12_700), height: Int(size.height * 0.7 * 12_700))
        let frame = frame ?? centered(width: Double(fitted.width) / 12_700, height: Double(fitted.height) / 12_700, on: slide)
        let part = draft.newPartName(folder + "media/image-skyfolio", picture.pathExtension)
        draft.add(data, as: part)
        try draft.declare(picture.type, for: part, byExtension: true)
        let relationship = try draft.connect(canvas.part, to: part, type: "image")
        let shape = names.p("pic", [], [
            names.p("nvPicPr", [], [names.p("cNvPr", [("id", String(canvas.next)), ("name", "Picture \(canvas.next - 1)"), ("descr", description)]),
                                    names.p("cNvPicPr", [], [names.a("picLocks", [("noChangeAspect", "1")])]), names.p("nvPr")]),
            names.p("blipFill", [], [MarkupElement(names.drawing + "blip", .drawing, [names.r("embed", relationship)]), names.a("stretch", [], [names.a("fillRect")])]),
            names.p("spPr", [], [Self.transform(frame, names: names), names.a("prstGeom", [("prst", "rect")], [names.a("avLst")])]),
        ])
        add(shape, to: canvas)
        return shape.id
    }

    /// 一张表格，返回这个形状。
    @discardableResult
    public mutating func addTable(_ rows: [[[RichRun]]], hasHeader: Bool = true, to slide: Int, frame: SlideFrame? = nil) throws -> Int {
        guard !rows.isEmpty, rows.count <= 500, rows.allSatisfy({ $0.count <= 100 }) else { throw EditError.tooMuch }
        let canvas = try canvas(slide), names = canvas.names
        let height = Double(rows.count) * 29.2
        var frame = frame ?? centered(width: size.width * 0.8, height: min(height, size.height * 0.8), on: slide)
        frame.height = height
        let table = Self.newTable(rows, hasHeader: hasHeader, width: Int(frame.width * 12_700), names: names)
        let uri = draft.isStrict ? "http://purl.oclc.org/ooxml/drawingml/table" : "http://schemas.openxmlformats.org/drawingml/2006/table"
        let shape = names.p("graphicFrame", [], [
            names.p("nvGraphicFramePr", [], [names.p("cNvPr", [("id", String(canvas.next)), ("name", "Table \(canvas.next - 1)")]),
                                             names.p("cNvGraphicFramePr", [], [names.a("graphicFrameLocks", [("noGrp", "1")])]), names.p("nvPr")]),
            Self.transform(frame, names: names, isFrame: true),
            names.a("graphic", [], [names.a("graphicData", [("uri", uri)], [table])]),
        ])
        add(shape, to: canvas)
        return shape.id
    }

    /// 原样复制一个，往右下错开一点。
    @discardableResult
    public mutating func duplicateShape(_ id: Int) throws -> Int {
        let (place, outer) = try shapePlace(id)
        guard let root = draft.root(place.part), let index = outer.path.count > 1 ? outer.parent.children.firstIndex(where: { $0.element === outer.element }) : nil else { throw EditError.unsupportedPlace }
        let first = Self.nextShapeID(in: root)
        var numbers: [String: String] = [:]
        for (index, element) in outer.element.family.filter({ $0.local == "cNvPr" && $0.namespace == .presentation }).enumerated() {
            numbers[element["id"] ?? ""] = String(first + index)
        }
        let copy = outer.element.copied().rewritten { element in
            // 扩展里还有一个全文件唯一的编号（creationId），复制出来的不能一样。
            if element.local == "cNvPr", element.namespace == .presentation { return element.setting("id", numbers[element["id"] ?? ""]).without(["extLst"]) }
            // 连接线连着一起复制的那几个；连到外面的断开，和 PowerPoint 一样。
            if element.local == "stCxn" || element.local == "endCxn", element.namespace == .drawing { return numbers[element["id"] ?? ""].map { element.setting("id", $0) } }
            return element
        }
        guard let copy, let shape = Self.isShape(copy) ? copy : Self.shapes(in: outer.parent.with(children: [.element(copy)])).first else { throw EditError.unsupportedPlace }
        var children = outer.parent.children
        children.insert(.element(copy), at: index + 1)
        replace(Place(part: outer.part, path: outer.path.dropLast()), with: [.element(outer.parent.with(children: children))])
        if var frame = frame(of: shape.id) {
            frame.x += 14
            frame.y += 14
            try setFrame(shape.id, frame)
        }
        return shape.id
    }

    /// 挪到最上面或者最下面。
    public mutating func arrange(_ id: Int, toFront: Bool) throws {
        let (_, outer) = try shapePlace(id)
        var children = outer.parent.children
        guard let index = children.firstIndex(where: { $0.element === outer.element }) else { throw EditError.missingParagraph }
        children.remove(at: index)
        let shapes = children.indices.filter { children[$0].element.map { Self.isShape($0) || $0.namespace == .compatibility } == true }
        guard let first = shapes.first, let last = shapes.last else { return }
        children.insert(.element(outer.element), at: toFront ? last + 1 : first)
        replace(Place(part: outer.part, path: outer.path.dropLast()), with: [.element(outer.parent.with(children: children))])
    }

    /// `ppt/`。
    var folder: String { main.lastIndex(of: "/").map { String(main[...$0]) } ?? "" }
}
