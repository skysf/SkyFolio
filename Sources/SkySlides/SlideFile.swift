import Foundation
import SkyDocs
import SkyOPC
// 道理同 SkyWord：选区、格式改动这些共用的类型跟着一起带出去。
@_exported import SkyRichText

public enum SlideReadError: Error, LocalizedError {
    case invalidDocument, passwordProtected, legacyFormat

    public var errorDescription: String? {
        switch self {
        case .invalidDocument: String(localized: "This file is damaged or isn’t a PowerPoint Open XML presentation.")
        case .passwordProtected: String(localized: "This presentation is password-protected. SkyFolio can’t open protected files yet.")
        case .legacyFormat: String(localized: "This is an old-style PowerPoint file. Save it as .pptx in PowerPoint first.")
        }
    }
}

/// 一份能改的 PPT。值类型，做法和 WordFile 一样：树不可变，存盘只重写碰过的几个元素，别的照抄。
public struct SlideFile: Sendable {
    public enum Lock: Equatable, Sendable {
        /// 设了「修改密码」。
        case protected
        case signed
        case unsupported

        public var message: String {
            switch self {
            case .protected: String(localized: "This presentation needs a password to be changed. Remove it in PowerPoint first.")
            case .signed: String(localized: "This presentation is digitally signed. Editing it would break the signature.")
            case .unsupported: String(localized: "SkyFolio can show this presentation but can’t edit it safely.")
            }
        }
    }

    /// 一页。`id` 是它在页目录里那一项的元素编号，换了先后也不变。
    public struct Slide: Equatable, Sendable, Identifiable {
        public let id: Int
        public let part: String
        public let isHidden: Bool
    }

    public static let byteLimit = 256 * 1024 * 1024
    /// 所有页面的 XML 加起来的上限：再大的多半是坏文件。
    private static let markupLimit = 96 * 1024 * 1024

    public let lock: Lock?
    var draft: PackageDraft
    let main: String
    /// 页的宽高（磅）。
    public let size: (width: Double, height: Double)
    /// 上一次改的是哪个部件：接着改多半还是它，先从它找起。
    var recent: String?

    public init(_ data: Data) throws {
        guard data.count <= Self.byteLimit else { throw DocumentReadError.tooLarge }
        let package: OPCPackage, main: String
        do {
            package = try OPCPackage(data: data)
            guard let path = try package.relationships(of: "").first(where: { !$0.isExternal && $0.hasType("officeDocument") })?.target else { throw SlideReadError.invalidDocument }
            main = path
        } catch PackageError.passwordProtected { throw SlideReadError.passwordProtected }
        catch PackageError.legacyOLE { throw SlideReadError.legacyFormat }
        catch is PackageError { throw SlideReadError.invalidDocument }

        var draft = PackageDraft(package)
        var budget = Self.markupLimit
        func load(_ part: String) throws {
            guard draft.root(part) == nil else { return }
            budget -= package.entry(part)?.uncompressedSize ?? 0
            guard budget >= 0 else { throw DocumentReadError.tooLarge }
            try draft.load(part, maxBytes: 32 * 1024 * 1024)
        }
        do {
            try load(main)
            if package.has(OPCPackage.relationshipsPart(for: main)) { try load(OPCPackage.relationshipsPart(for: main)) }
        } catch is PackageError { throw SlideReadError.invalidDocument }
        catch is MarkupTree.Issue { throw SlideReadError.invalidDocument }
        guard let root = draft.root(main), root.namespace == .presentation, root.local == "presentation" else { throw SlideReadError.invalidDocument }

        // 每一页，连同它用的版式、母版、主题、备注。哪个读不出来，就只看不改。
        var isBroken = false
        var waiting = draft.relationships(of: main).filter { !$0.isExternal && ["slide", "theme", "slideMaster", "notesMaster"].contains(where: $0.hasType) }.map(\.target)
        var seen = Set(waiting)
        while let part = waiting.popLast() {
            guard package.has(part) else { isBroken = true; continue }
            do {
                try load(part)
                let relationships = OPCPackage.relationshipsPart(for: part)
                if package.has(relationships) { try load(relationships) }
            } catch let error as DocumentReadError { throw error } catch { isBroken = true; continue }
            for next in draft.relationships(of: part) where !next.isExternal && ["slideLayout", "slideMaster", "theme", "notesSlide"].contains(where: next.hasType) {
                if seen.insert(next.target).inserted { waiting.append(next.target) }
            }
        }
        // 同名条目的包写回去会丢掉一个；前缀没声明的部件我们拼不出新元素。
        let names = package.zip.entries.map { Array($0.name.utf8) }
        var lock: Lock?
        let slides = Self.slides(in: draft, main: main)
        if isBroken || Set(names).count != names.count || SlideNames(root) == nil || slides.contains(where: { SlideNames(draft.root($0.part)) == nil }) { lock = .unsupported }
        if root.find("modifyVerifier") != nil { lock = .protected }
        if package.zip.entries.contains(where: { $0.name.lowercased().hasPrefix("_xmlsignatures/") && !$0.isDirectory }) { lock = .signed }
        let extent = root.find("sldSz")
        func points(_ name: String, _ fallback: Double) -> Double { extent?[name].flatMap(Double.init).map { min(5_000, max(20, $0 / 12_700)) } ?? fallback }
        size = (points("cx", 720), points("cy", 540))
        self.draft = draft
        self.main = main
        self.lock = lock
    }

    // MARK: - 页

    public var slides: [Slide] { Self.slides(in: draft, main: main) }

    private static func slides(in draft: PackageDraft, main: String) -> [Slide] {
        guard let list = draft.root(main)?.find("sldIdLst") else { return [] }
        let targets = Dictionary(draft.relationships(of: main).map { ($0.id, $0.target) }, uniquingKeysWith: { first, _ in first })
        return list.elements.compactMap { entry in
            guard entry.local == "sldId", let part = entry.attribute("id", .relationships).flatMap({ targets[$0] }), let root = draft.root(part) else { return nil }
            return Slide(id: entry.id, part: part, isHidden: root["show"].map { $0 == "0" || $0 == "false" } ?? false)
        }
    }

    /// 某个部件连着的另一个（版式、母版、主题、备注）。
    func linked(_ part: String, _ type: String) -> String? { draft.relationships(of: part).first { !$0.isExternal && $0.hasType(type) }?.target }

    func notes(of slide: String) -> String? { linked(slide, "notesSlide").flatMap { draft.root($0) != nil ? $0 : nil } }

    /// 备注页上写备注的那个文本框。
    func notesBody(_ part: String) -> MarkupElement? {
        guard let tree = draft.root(part)?.find("cSld")?.find("spTree") else { return nil }
        let shape = Self.shapes(in: tree).first { Self.placeholder(of: $0)?.type == "body" }
        return shape?.find("txBody")
    }

    // MARK: - 找

    struct Place {
        let part: String
        let path: [MarkupElement]
        var element: MarkupElement { path[path.count - 1] }
        var parent: MarkupElement { path[path.count - 2] }
        /// 它在哪个文本框（或表格的格子）里。
        var body: MarkupElement? { path.last { $0.local == "txBody" } }
        var shape: MarkupElement? { path.last { SlideFile.isShape($0) } }
        /// 字的样子照哪个形状继承。表格里的字不跟占位符走。
        var textShape: MarkupElement? { shape.flatMap { $0.local == "graphicFrame" ? nil : $0 } }
    }

    static func isParagraph(_ element: MarkupElement) -> Bool { element.namespace == .drawing && element.local == "p" }
    static func isShape(_ element: MarkupElement) -> Bool {
        element.namespace == .presentation && ["sp", "pic", "graphicFrame", "grpSp", "cxnSp"].contains(element.local)
    }

    func place(of id: Int) -> Place? {
        func search(_ part: String) -> Place? {
            guard let path = draft.root(part)?.path(to: id, descend: { !Self.isParagraph($0) }), path.count > 1 else { return nil }
            return Place(part: part, path: path)
        }
        // 接着改多半还在同一页。
        if let recent, let found = search(recent) { return found }
        let parts = slides.map(\.part)
        for part in parts where part != recent { if let found = search(part) { return found } }
        for part in parts { if let notes = notes(of: part), notes != recent, let found = search(notes) { return found } }
        return nil
    }

    mutating func replace(_ place: Place, with nodes: [MarkupNode]) {
        guard let root = draft.root(place.part)?.replacing(place.element.id, with: nodes, descend: { !Self.isParagraph($0) }) else { return }
        draft.setRoot(root, of: place.part)
        recent = place.part
    }

    /// 哪一页（备注算在它那一页）。
    public func slide(containing element: Int) -> Slide? {
        guard let part = place(of: element)?.part else { return nil }
        return slides.first { $0.part == part || notes(of: $0.part) == part }
    }

    // MARK: - 形状

    /// 一层里的形状。`mc:AlternateContent` 是新版画法和退路二选一：新版那支里是普通形状（带公式的文本框）就用它，
    /// 是我们画不出的（新式图表）就用退路那支，多半是一张图。
    static func shapes(in tree: MarkupElement) -> [MarkupElement] {
        tree.elements.flatMap { element -> [MarkupElement] in
            if isShape(element) { return [element] }
            guard element.namespace == .compatibility, element.local == "AlternateContent" else { return [] }
            let branches = ["Choice", "Fallback"].compactMap { name in element.elements.first { $0.local == name } }.map(shapes)
            return branches.first { $0.contains { ["sp", "pic", "grpSp", "cxnSp"].contains($0.local) } } ?? branches.last { !$0.isEmpty } ?? []
        }
    }

    struct Placeholder: Equatable {
        let type: String
        let index: String?
    }

    static func placeholder(of shape: MarkupElement) -> Placeholder? {
        let holder = shape.elements.first { ["nvSpPr", "nvPicPr", "nvGraphicFramePr"].contains($0.local) }?.find("nvPr")?.find("ph")
        return holder.map { Placeholder(type: $0["type"] ?? "obj", index: $0["idx"]) }
    }

    static func properties(of shape: MarkupElement) -> MarkupElement? {
        shape.elements.first { $0.namespace == .presentation && $0.local.hasPrefix("nv") }?.find("cNvPr")
    }

    // MARK: - 写回去

    /// 核对过才给（设计第十节第 3 条）：没动的部件逐字节不变，动过的用系统解析器重读、逐个元素比；
    /// 最后再当成一份新文件打开，页数、每页的内容都得对得上。
    public func encoded() throws -> Data {
        let data: Data
        do { data = try draft.encoded() } catch is PackageDraft.Issue { throw EditError.verificationFailed }
        guard !draft.isUntouched else { return data }
        let saved = try SlideFile(data)
        guard saved.lock == nil, saved.slides.count == slides.count, saved.slides.map(\.part) == slides.map(\.part) else { throw EditError.verificationFailed }
        return data
    }
}

extension SlideFile: EditableFile {
    public typealias Page = SlidePage

    public var lockMessage: String? { lock?.message }
    /// 刚新建的：只有一页，什么都没写。
    public var isBlank: Bool {
        guard lock == nil, slides.count == 1, let tree = SlideScene.tree(draft.root(slides[0].part)) else { return false }
        return Self.shapes(in: tree).allSatisfy { shape in
            Self.placeholder(of: shape) != nil && Self.paragraphs(in: shape).allSatisfy { text(of: $0.id)?.isEmpty != false }
        }
    }

    /// 图片的字节：正文里引用的、版式和母版里引用的，都按各自部件的关系找。
    public func image(_ relationship: String, in part: String) -> Data? {
        guard let target = draft.relationships(of: part).first(where: { $0.id == relationship && !$0.isExternal })?.target else { return nil }
        return draft.data(target, maxBytes: 48 * 1024 * 1024)
    }

    public func trail(to element: Int) -> [Int] {
        if slides.contains(where: { $0.id == element }) { return [element] }
        guard let place = place(of: element) else { return [] }
        // 最外面是它在的那一页：删一页和改这一页上的字是同一处。
        let slide = slides.first { $0.part == place.part || notes(of: $0.part) == place.part }
        return (slide.map { [$0.id] } ?? []) + place.path.map(\.id)
    }

    public func wholeParagraphs(in block: Int) -> [RichSelection] {
        guard let element = place(of: block)?.element else { return [] }
        return Self.paragraphs(in: element).map { whole($0.id) }
    }

    /// 加在一段后面的是几段字；加在一页后面、整份最后的，是新的几页。
    @discardableResult
    public mutating func insertBlocks(_ blocks: [RichBlock], after anchor: Int?) throws -> [Int] {
        guard let anchor else { return try addSlides(blocks, after: nil) }
        if slides.contains(where: { $0.id == anchor }) { return try addSlides(blocks, after: .some(anchor)) }
        guard let place = place(of: anchor), Self.isParagraph(place.element) else { throw EditError.unsupportedPlace }
        return try insertParagraphs(blocks, after: anchor)
    }

    /// 删几段字、几个形状、几页。文本框里至少留一段空的。
    public mutating func deleteBlocks(_ blocks: [Int]) throws {
        for id in blocks {
            if slides.contains(where: { $0.id == id }) { try deleteSlide(id); continue }
            guard let place = place(of: id) else { throw EditError.missingParagraph }
            if Self.isShape(place.element) { try deleteShape(id); continue }
            var (_, content) = try editable(id)
            if Self.paragraphs(in: place.parent).count > 1 { replace(place, with: []) } else {
                content.delete(0..<content.length)
                replace(place, with: [.element(content.rebuilt())])
            }
        }
    }

    /// 插到选中的字所在的那一页上。PPT 的图是单独的形状，不夹在字里。
    public mutating func insertImage(_ data: Data, description: String, in selection: RichSelection) throws -> RichPoint {
        guard let slide = slide(containing: selection.start.paragraph) else { throw EditError.missingParagraph }
        try addPicture(data, description: description, to: slide.id)
        return selection.end
    }

    /// 页面上拖动、按键、点按钮：`{action, object, x, y, width, height}`，长度是磅。
    public mutating func act(_ message: [String: Any]) throws -> EditOutcome? {
        func number(_ name: String) -> Double? { (message[name] as? NSNumber)?.doubleValue }
        let object = message["object"] as? Int, section = message["section"] as? Int
        switch message["action"] as? String {
        case "place":
            guard let object, var frame = frame(of: object), let x = number("x"), let y = number("y"), let width = number("width"), let height = number("height") else { return nil }
            let isMove = abs(width - frame.width) < 0.02 && abs(height - frame.height) < 0.02
            (frame.x, frame.y) = (x, y)
            if !isMove { (frame.width, frame.height) = (width, height) }
            try setFrame(object, frame)
            return EditOutcome(isMove ? String(localized: "Move") : String(localized: "Resize"), object: object)
        case "remove":
            guard let object else { return nil }
            try deleteShape(object)
            return EditOutcome(String(localized: "Delete"))
        case "notes":
            guard let section else { return nil }
            return EditOutcome(String(localized: "Add Notes"), selection: RichSelection(at: RichPoint(paragraph: try openNotes(of: section), offset: 0)))
        case "picture":
            guard let section, let data = (message["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { throw EditError.unsupportedImage }
            return EditOutcome(String(localized: "Insert Picture"), object: try addPicture(data, description: "", to: section))
        default: return nil
        }
    }
}
