import Foundation
import SkyDocs
import SkyOPC
// 用 Word 编辑的地方都要用到选区、格式改动这些共用的类型，跟着一起带出去。
@_exported import SkyRichText

/// 一份能改的 Word 文档。
///
/// 值类型，里面是不可变的树：改出来是新的一份，旧的照样完整，撤销、版本历史、后台保存都直接拿着旧的那份用。
/// 存盘时只重写动过的部件，动过的部件里也只重写动过的那几段（MarkupTree）；图片、样式、宏、不认识的部件整个照抄（硬规矩第 3 条）。
public struct WordFile: Sendable {
    /// 能打开、但不能改的原因。
    public enum Lock: Equatable, Sendable {
        /// 在 Word 里设了「限制编辑」。
        case protected
        /// 有数字签名：改一个字签名就失效。
        case signed
        /// XML 的写法不寻常，改了不敢保证写得回去。
        case unsupported

        public var message: String {
            switch self {
            case .protected: String(localized: "Editing is restricted in this document. Turn the restriction off in Word first.")
            case .signed: String(localized: "This document is digitally signed. Editing it would break the signature.")
            case .unsupported: String(localized: "SkyFolio can show this document but can’t edit it safely.")
            }
        }
    }

    /// 正文以外也能改的几处：页眉、页脚、脚注、尾注，各在自己的部件里。
    public struct Story: Equatable, Sendable {
        public enum Kind: Sendable { case body, header, footer, footnotes, endnotes }
        public let kind: Kind
        public let part: String
    }

    public let lock: Lock?
    public let stories: [Story]
    let main: String
    var draft: PackageDraft
    private(set) var styleSheet = WordStyleSheet(styles: nil, theme: nil, settings: nil)

    public static let byteLimit = DocxReader.byteLimit

    /// 读得出内容的都打得开；`lock` 不是 nil 的只能看。
    public init(_ data: Data) throws {
        guard data.count <= Self.byteLimit else { throw DocumentReadError.tooLarge }
        let package: OPCPackage, main: String, relationships: [Relationship]
        do {
            package = try OPCPackage(data: data)
            guard let path = try package.relationships(of: "").first(where: { !$0.isExternal && $0.hasType("officeDocument") })?.target else {
                throw WordReadError.invalidDocument
            }
            main = path
            relationships = try package.relationships(of: path)
        } catch PackageError.passwordProtected { throw WordReadError.passwordProtected }
        catch PackageError.legacyOLE { throw WordReadError.legacyFormat }
        catch is PackageError { throw WordReadError.invalidDocument }

        var draft = PackageDraft(package)
        var stories = [Story(kind: .body, part: main)]
        var lock: Lock?
        func load(_ part: String) {
            guard package.has(part) else { return }
            do { try draft.load(part) } catch { lock = .unsupported }
        }
        load(main)
        for relationship in relationships where !relationship.isExternal {
            let kinds: [(String, Story.Kind)] = [("header", .header), ("footer", .footer), ("footnotes", .footnotes), ("endnotes", .endnotes)]
            if let kind = kinds.first(where: { relationship.hasType($0.0) })?.1 {
                load(relationship.target)
                if !stories.contains(where: { $0.part == relationship.target }) { stories.append(Story(kind: kind, part: relationship.target)) }
            } else if ["styles", "numbering", "settings", "theme"].contains(where: relationship.hasType) {
                load(relationship.target)
            }
        }
        // 同名条目的包写回去会丢掉一个；前缀没声明的部件我们拼不出新元素。
        let names = package.zip.entries.map { Array($0.name.utf8) }
        if Set(names).count != names.count || draft.root(main).flatMap(WordNames.init) == nil { lock = .unsupported }
        if package.zip.entries.contains(where: { $0.name.lowercased().hasPrefix("_xmlsignatures/") && !$0.isDirectory }) { lock = .signed }
        if let settings = relationships.first(where: { !$0.isExternal && $0.hasType("settings") }).flatMap({ draft.root($0.target) }),
           let protection = settings.child("documentProtection"), protection["edit"] != "none",
           WordElement.onOff(protection["enforcement"] ?? "0") {
            lock = .protected
        }
        self.main = main
        self.draft = draft
        self.stories = stories.filter { story in story.kind == .body || draft.root(story.part).flatMap(WordNames.init) != nil }
        self.lock = lock
        styleSheet = WordStyleSheet(self)
    }

    /// 在 Word 里开着「修订」：在这里改的不会留下修订记录，得告诉用户。
    public var tracksChanges: Bool { settings?.child("trackRevisions").map { WordElement.onOff($0["val"] ?? "1") } ?? false }

    var settings: MarkupElement? { root(of: "settings") }
    var body: MarkupElement? { draft.root(main)?.child("body") }

    /// 正文引用的某一类部件的根元素（样式、编号……）。
    func root(of type: String) -> MarkupElement? { part(of: type).flatMap(draft.root) }

    func part(of type: String) -> String? {
        draft.relationships(of: main).first { !$0.isExternal && $0.hasType(type) }?.target
    }

    // MARK: - 找到、换掉一个元素

    /// 往下找段落时要走进去的几种：段落里面不用找，里面都是字和格式。
    static func isContainer(_ element: MarkupElement) -> Bool {
        element.namespace == .word && containers.contains(element.local)
    }

    private static let containers: Set<String> = ["document", "body", "hdr", "ftr", "footnotes", "footnote", "endnotes", "endnote",
                                                  "tbl", "tr", "tc", "sdt", "sdtContent", "customXml", "ins", "moveTo"]

    struct Place {
        let part: String
        /// 从部件的根到它自己。
        let path: [MarkupElement]
        var element: MarkupElement { path[path.count - 1] }
        var parent: MarkupElement { path[path.count - 2] }
    }

    func place(of id: Int) -> Place? {
        for story in stories {
            if let path = draft.root(story.part)?.path(to: id, descend: Self.isContainer), path.count > 1 { return Place(part: story.part, path: path) }
        }
        return nil
    }

    /// 换掉一个元素（`nodes` 空着就是删掉）。
    mutating func replace(_ place: Place, with nodes: [MarkupNode]) {
        guard var root = draft.root(place.part)?.replacing(place.element.id, with: nodes, descend: Self.isContainer) else { return }
        guard root !== draft.root(place.part) else { return }
        // 外面套着内容控件的：道理同 WordParagraph.unbound。
        for control in place.path.dropLast() where control.local == "sdt" {
            guard let properties = control.child("sdtPr") else { continue }
            let kept = properties.children.filter { $0.element.map { ["showingPlcHdr", "dataBinding"].contains($0.local) } != true }
            if kept.count < properties.children.count {
                root = root.replacing(properties.id, with: [.element(properties.with(children: kept))], descend: Self.isContainer) ?? root
            }
        }
        setRoot(root, of: place.part)
    }

    mutating func setRoot(_ root: MarkupElement, of part: String) {
        guard draft.root(part) !== root else { return }
        draft.setRoot(root, of: part)
        if part == self.part(of: "styles") { styleSheet = WordStyleSheet(self) }
    }

    // MARK: - 写回去

    /// 写成一份新的 .docx，并核对过（设计第十节第 3 条）：没动的部件逐字节不变；动过的换系统自带的 XML 解析器重新读一遍，
    /// 逐个元素比；最后再当成一份新文件打开，读出来的内容和正在改的这一份一样。对不上就抛错，原文件不动。
    public func encoded() throws -> Data {
        let data: Data
        do { data = try draft.encoded() } catch is PackageDraft.Issue { throw EditError.verificationFailed }
        guard !draft.isUntouched else { return data }
        guard try DocxReader.read(data).hasSameContent(as: model()) else { throw EditError.verificationFailed }
        return data
    }

    /// AI 读到的、存盘时核对的内容：都从正在改的这一份来。`names` 让同一段话前后几次的编号不变。
    public func model(names: BlockNames? = nil) throws -> DocumentModel {
        let parts = EditedWordParts(self)
        guard let body = try parts.read(main).child("body") else { throw WordReadError.invalidDocument }
        return try WordDocumentReader(package: parts, main: main, names: names).model(body)
    }
}

extension WordFile: EditableFile {
    public typealias Page = WordPage

    public static func opened(_ data: Data) throws -> (file: WordFile, model: DocumentModel) {
        let model = try DocxReader.read(data)
        return (try WordFile(data), model)
    }

    public var lockMessage: String? { lock?.message }
    public var notice: String? {
        tracksChanges ? String(localized: "This document tracks changes in Word. Edits made here are saved without being marked as changes.") : nil
    }
    public var isBlank: Bool { (try? model().blocks.allSatisfy { $0.text.isEmpty && $0.table == nil }) ?? false }

    /// 某个部件里引用的图片的字节（正文里的图、页眉里的图）。新插进来还没存盘的也找得到。
    public func image(_ relationship: String, in part: String) -> Data? {
        guard let target = draft.relationships(of: part).first(where: { $0.id == relationship && !$0.isExternal })?.target else { return nil }
        return draft.data(target, maxBytes: 32 * 1024 * 1024)
    }

    public func trail(to element: Int) -> [Int] { place(of: element)?.path.map(\.id) ?? [] }

    public func cells(around paragraph: Int) -> (first: [Int], index: Int)? {
        guard let place = place(of: paragraph), let table = place.path.lastIndex(where: \.isTable) else { return nil }
        let cells = WordPage.tableCells(of: place.path[table])
        guard let index = cells.firstIndex(where: { cell in place.path.contains { $0 === cell } }) else { return nil }
        return (cells.map { Self.paragraphs(in: $0).first?.id ?? 0 }, index)
    }

    public mutating func setStyle(_ selection: RichSelection, named name: String) throws { try setStyle(selection, try style(name)) }
}

/// 从正在改的树里取部件，给 WordDocumentReader 读。没读进树里的（批注……）还从原文件取。
final class EditedWordParts: WordParts {
    private let file: WordFile
    private let original: WordPackage

    init(_ file: WordFile) {
        self.file = file
        original = WordPackage(file.draft.package)
    }

    func relationships(of part: String) throws -> [Relationship] {
        part == file.main ? file.draft.relationships(of: part) : try original.relationships(of: part)
    }

    func read(_ path: String) throws -> WordElement {
        guard let root = file.draft.root(path) else { return try original.read(path) }
        return WordElement(root)
    }

    func checkTime() throws { try original.checkTime() }
}

extension WordElement {
    /// 照 XMLScanner 的规矩从无损的树里挑：不认识的命名空间、`extLst` 整棵跳过，`mc:AlternateContent` 选一支。
    /// 两条路读出来要一样，存盘时就拿它们互相核对（WordFile.encoded）。
    convenience init(_ root: MarkupElement) {
        self.init(root, prefixes: Self.declared(root, over: [:]))
    }

    private convenience init(_ element: MarkupElement, prefixes: [String: OfficeNamespace]) {
        var attributes: [String: String] = [:]
        for attribute in element.attributes where !attribute.name.hasPrefix("xmlns") {
            switch attribute.namespace {
            case .none: attributes[attribute.name] = attribute.value
            case .word: attributes["w:" + attribute.local] = attribute.value
            case .relationships: attributes["r:" + attribute.local] = attribute.value
            default: if attributes[attribute.name] == nil { attributes[attribute.name] = attribute.value }
            }
        }
        self.init(element.local, namespace: Self.uri(element.namespace), attributes: attributes, source: element.id)
        text = element.text
        append(element.children, prefixes: prefixes)
    }

    private func append(_ nodes: [MarkupNode], prefixes: [String: OfficeNamespace]) {
        for case .element(let element) in nodes {
            let known = Self.declared(element, over: prefixes)
            if element.namespace == .compatibility {
                if element.local == "AlternateContent", let branch = Self.branch(of: element, prefixes: known) { append(branch.children, prefixes: known) }
                continue
            }
            guard Self.isRead(element.namespace), element.local != "extLst" else { continue }
            children.append(WordElement(element, prefixes: known))
        }
    }

    /// 第一个要的命名空间都认识的 Choice，没有就 Fallback。
    static func branch(of alternatives: MarkupElement, prefixes: [String: OfficeNamespace]) -> MarkupElement? {
        alternatives.elements.first { branch in
            guard branch.namespace == .compatibility else { return false }
            if branch.local == "Fallback" { return true }
            guard branch.local == "Choice" else { return false }
            let known = declared(branch, over: prefixes)
            let required = (branch["Requires"] ?? "").split(whereSeparator: \.isWhitespace)
            return !required.isEmpty && required.allSatisfy { known[String($0)].map(isRead) == true }
        }
    }

    static func declared(_ element: MarkupElement, over prefixes: [String: OfficeNamespace]) -> [String: OfficeNamespace] {
        var result = prefixes
        for attribute in element.attributes where attribute.name.hasPrefix("xmlns:") {
            result[attribute.local] = OfficeNamespace(attribute.value)
        }
        return result
    }

    private static func isRead(_ namespace: OfficeNamespace) -> Bool {
        switch namespace {
        case .word, .math, .drawing, .wordDrawing, .picture, .chart, .diagram, .wordShape, .vml, .office: true
        default: false
        }
    }

    private static func uri(_ namespace: OfficeNamespace) -> String {
        switch namespace {
        case .word: "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
        case .math: "http://schemas.openxmlformats.org/officeDocument/2006/math"
        default: "drawing"
        }
    }
}

extension DocumentModel {
    /// 两份内容一样不一样：每一块的种类、文字、级别、表格，和批注、脚注、修订。编号不比，它们不在文件里。
    /// 文字按标量比：String 的 `==` 把规范等价的两种写法当成一样，写坏了也看不出来。
    func hasSameContent(as other: DocumentModel) -> Bool {
        func same(_ a: String, _ b: String) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }
        guard blocks.count == other.blocks.count, annotations.count == other.annotations.count, unreadable == other.unreadable else { return false }
        let sameBlocks = zip(blocks, other.blocks).allSatisfy { a, b in
            guard a.kind == b.kind, a.level == b.level, same(a.text, b.text) else { return false }
            switch (a.table, b.table) {
            case (nil, nil): return true
            case let (x?, y?):
                return x.columns == y.columns && x.headerRows == y.headerRows && x.merged == y.merged && x.rows.count == y.rows.count
                    && zip(x.rows, y.rows).allSatisfy { $0.count == $1.count && zip($0, $1).allSatisfy(same) }
            default: return false
            }
        }
        return sameBlocks && zip(annotations, other.annotations).allSatisfy { a, b in
            a.kind == b.kind && same(a.text, b.text) && a.anchors.count == b.anchors.count && a.author == b.author && a.date == b.date && a.change == b.change
        }
    }
}
