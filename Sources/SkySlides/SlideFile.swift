import Foundation
import SkyDocs
import SkyOPC
import SkyRichText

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

public enum SlideEditError: Error, Equatable, LocalizedError {
    case locked(SlideFile.Lock)
    case missing
    case unsupportedPlace
    case unsupportedImage
    case lastSlide
    case verificationFailed

    public var errorDescription: String? {
        switch self {
        case .locked(let lock): lock.message
        case .missing: String(localized: "That part of the presentation has changed. Try again.")
        case .unsupportedPlace: String(localized: "SkyFolio can’t change this part of the presentation. Nothing was changed.")
        case .unsupportedImage: String(localized: "Presentations take PNG, JPEG, GIF, BMP or TIFF pictures.")
        case .lastSlide: String(localized: "A presentation needs at least one slide.")
        case .verificationFailed: String(localized: "The saved presentation didn’t match your edits, so the original file was left as it was.")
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
    private var recent: String?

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
        let names = package.zip.entries.map { Array($0.name.utf8) }
        var lock: Lock?
        if isBroken || Set(names).count != names.count { lock = .unsupported }
        if root.child("modifyVerifier") != nil { lock = .protected }
        if package.zip.entries.contains(where: { $0.name.lowercased().hasPrefix("_xmlsignatures/") && !$0.isDirectory }) { lock = .signed }
        let extent = root.child("sldSz")
        func points(_ name: String, _ fallback: Double) -> Double { extent?[name].flatMap(Double.init).map { min(5_000, max(20, $0 / 12_700)) } ?? fallback }
        size = (points("cx", 720), points("cy", 540))
        self.draft = draft
        self.main = main
        self.lock = lock
        if self.slides.contains(where: { SlideNames(self.draft.root($0.part)) == nil }) {
            self.init(self, lock: lock ?? .unsupported)
        }
    }

    private init(_ other: SlideFile, lock: Lock) {
        self.lock = lock
        draft = other.draft
        main = other.main
        size = other.size
    }

    // MARK: - 页

    public var slides: [Slide] {
        guard let list = draft.root(main)?.child("sldIdLst") else { return [] }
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
        guard let tree = draft.root(part)?.child("cSld")?.child("spTree") else { return nil }
        let shape = Self.shapes(in: tree).first { Self.placeholder(of: $0)?.type == "body" }
        return shape?.child("txBody")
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
    }

    static func isParagraph(_ element: MarkupElement) -> Bool { element.namespace == .drawing && element.local == "p" }
    static func isShape(_ element: MarkupElement) -> Bool {
        element.namespace == .presentation && ["sp", "pic", "graphicFrame", "grpSp", "cxnSp"].contains(element.local)
    }

    func place(of id: Int) -> Place? {
        var parts = slides.map(\.part)
        if let recent, let index = parts.firstIndex(of: recent) { parts.swapAt(0, index) }
        for part in parts.flatMap({ [$0, notes(of: $0)].compactMap { $0 } }) {
            if let path = draft.root(part)?.path(to: id, descend: { !Self.isParagraph($0) }), path.count > 1 { return Place(part: part, path: path) }
        }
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

    /// 一层里的形状。`mc:AlternateContent` 是新版画法和退路二选一，编辑的是新版那支里的，退路那支照抄。
    static func shapes(in tree: MarkupElement) -> [MarkupElement] {
        tree.elements.flatMap { element -> [MarkupElement] in
            if isShape(element) { return [element] }
            guard element.namespace == .compatibility, element.local == "AlternateContent" else { return [] }
            let branch = element.elements.first { $0.local == "Fallback" } ?? element.elements.first { $0.local == "Choice" }
            return branch.map(shapes) ?? []
        }
    }

    struct Placeholder: Equatable {
        let type: String
        let index: String?
    }

    static func placeholder(of shape: MarkupElement) -> Placeholder? {
        let holder = shape.elements.first { ["nvSpPr", "nvPicPr", "nvGraphicFramePr"].contains($0.local) }?.child("nvPr")?.child("ph")
        return holder.map { Placeholder(type: $0["type"] ?? "obj", index: $0["idx"]) }
    }

    static func properties(of shape: MarkupElement) -> MarkupElement? {
        shape.elements.first { $0.namespace == .presentation && $0.local.hasPrefix("nv") }?.child("cNvPr")
    }

    /// 图片的字节：正文里引用的、版式和母版里引用的，都按各自部件的关系找。
    public func image(_ relationship: String, in part: String) -> Data? {
        guard let target = draft.relationships(of: part).first(where: { $0.id == relationship && !$0.isExternal })?.target else { return nil }
        return draft.data(target, maxBytes: 48 * 1024 * 1024)
    }

    // MARK: - 写回去

    /// 核对过才给（设计第十节第 3 条）：没动的部件逐字节不变，动过的用系统解析器重读、逐个元素比。
    public func encoded() throws -> Data {
        do { return try draft.encoded() } catch is PackageDraft.Issue { throw SlideEditError.verificationFailed }
    }
}

/// 新做的元素用这份文件自己的前缀：多半是 `a:`、`p:`。
struct SlideNames: Sendable {
    let drawing: String
    let presentation: String
    let relationships: String

    init?(_ root: MarkupElement?) {
        guard let root else { return nil }
        func prefix(_ namespace: OfficeNamespace) -> String? {
            root.attributes.first { $0.name.hasPrefix("xmlns:") && OfficeNamespace($0.value) == namespace }.map { $0.local + ":" }
        }
        guard let drawing = prefix(.drawing), let relationships = prefix(.relationships) else { return nil }
        self.drawing = drawing
        self.relationships = relationships
        presentation = root.name.contains(":") ? String(root.name[...root.name.lastIndex(of: ":")!]) : ""
    }

    /// DrawingML（`a:`）的属性都不带前缀。
    func a(_ local: String, _ attributes: [(String, String)] = [], _ children: [MarkupNode] = []) -> MarkupElement {
        MarkupElement(drawing + local, .drawing, attributes.map { MarkupAttribute($0.0, $0.1) }, children)
    }

    func p(_ local: String, _ attributes: [(String, String)] = [], _ children: [MarkupNode] = []) -> MarkupElement {
        MarkupElement(presentation + local, .presentation, attributes.map { MarkupAttribute($0.0, $0.1) }, children)
    }

    func r(_ local: String, _ value: String) -> MarkupAttribute { MarkupAttribute(relationships + local, value, namespace: .relationships) }
}
