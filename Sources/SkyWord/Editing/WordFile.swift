import Foundation
import SkyDocs
import SkyOPC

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
    let package: OPCPackage
    let main: String
    let relationships: [Relationship]
    var trees: [String: MarkupTree]
    private(set) var styleSheet = WordStyleSheet(styles: nil, theme: nil, settings: nil)
    /// 和打开时不一样的部件。
    private(set) var changed: Set<String> = []
    private(set) var added: [OPCPackage.NewPart] = []

    static let byteLimit = DocxReader.byteLimit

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

        var trees: [String: MarkupTree] = [:]
        var stories = [Story(kind: .body, part: main)]
        var lock: Lock?
        func load(_ part: String) {
            guard trees[part] == nil, package.has(part) else { return }
            do { trees[part] = try MarkupTree(package.data(part, maxBytes: 16 * 1024 * 1024)) }
            catch { lock = .unsupported }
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
        if Set(names).count != names.count || trees[main].flatMap({ WordNames($0.root) }) == nil { lock = .unsupported }
        if package.zip.entries.contains(where: { $0.name.lowercased().hasPrefix("_xmlsignatures/") && !$0.isDirectory }) { lock = .signed }
        if let settings = relationships.first(where: { !$0.isExternal && $0.hasType("settings") }).flatMap({ trees[$0.target] }),
           let protection = settings.root.child("documentProtection"), protection["edit"] != "none",
           WordElement.onOff(protection["enforcement"] ?? "0") {
            lock = .protected
        }
        self.package = package
        self.main = main
        self.relationships = relationships
        self.trees = trees
        self.stories = stories.filter { story in story.kind == .body || trees[story.part].flatMap { WordNames($0.root) } != nil }
        self.lock = lock
        styleSheet = WordStyleSheet(self)
    }

    /// 在 Word 里开着「修订」：在这里改的不会留下修订记录，得告诉用户。
    public var tracksChanges: Bool { settings?.child("trackRevisions").map { WordElement.onOff($0["val"] ?? "1") } ?? false }

    var settings: MarkupElement? { root(of: "settings") }
    var body: MarkupElement? { trees[main]?.root.child("body") }

    /// 正文引用的某一类部件的根元素（样式、编号……）。
    func root(of type: String) -> MarkupElement? { part(of: type).flatMap { trees[$0]?.root } }

    func part(of type: String) -> String? {
        currentRelationships.first { !$0.isExternal && $0.hasType(type) }?.target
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
            if let path = trees[story.part]?.root.path(to: id, descend: Self.isContainer), path.count > 1 { return Place(part: story.part, path: path) }
        }
        return nil
    }

    /// 换掉一个元素（`nodes` 空着就是删掉）。
    mutating func replace(_ place: Place, with nodes: [MarkupNode]) {
        guard var root = trees[place.part]?.root.replacing(place.element.id, with: nodes, descend: Self.isContainer) else { return }
        guard root !== trees[place.part]?.root else { return }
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
        guard trees[part]?.root !== root else { return }
        trees[part]?.root = root
        changed.insert(part)
        if part == self.part(of: "styles") { styleSheet = WordStyleSheet(self) }
    }

    /// 原来没有的部件（编号表）。
    mutating func add(_ tree: MarkupTree, as part: String) {
        trees[part] = tree
        changed.insert(part)
    }

    mutating func add(_ part: OPCPackage.NewPart) { added.append(part) }

    // MARK: - 部件之间的关系

    private var relationshipsPart: String { OPCPackage.relationshipsPart(for: main) }

    /// 加上新关系以后的。
    var currentRelationships: [Relationship] {
        guard let tree = trees[relationshipsPart] else { return relationships }
        let known = Set(relationships.map(\.id))
        return relationships + tree.root.elements.compactMap { element in
            guard let id = element["Id"], !known.contains(id), let type = element["Type"], let target = element["Target"] else { return nil }
            let external = element["TargetMode"] == "External"
            return Relationship(id: id, type: type, target: external ? target : OPCPackage.partName(target, from: main), isExternal: external)
        }
    }

    /// 某个部件自己的关系：页眉里的图片、链接按页眉的关系找。
    func relationships(of part: String) -> [Relationship] {
        part == main ? currentRelationships : (try? package.relationships(of: part)) ?? []
    }

    /// 正文多连一个部件或网址，返回关系编号。
    mutating func addRelationship(type: String, target: String, external: Bool = false) throws -> String {
        let part = relationshipsPart
        if trees[part] == nil {
            guard package.has(part) else { throw WordEditError.unsupportedPlace }
            trees[part] = try MarkupTree(package.data(part))
        }
        guard let tree = trees[part] else { throw WordEditError.unsupportedPlace }
        // 严格版的文件关系类型用另一套网址。
        let isStrict = relationships.contains { $0.type.hasPrefix("http://purl.oclc.org/") }
        let base = isStrict ? "http://purl.oclc.org/ooxml/officeDocument/relationships/" : "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
        if external, let same = currentRelationships.first(where: { $0.isExternal && $0.target == target && $0.hasType(type) }) { return same.id }
        let used = Set(currentRelationships.map(\.id))
        let id = (1...).lazy.map { "rId\($0)" }.first { !used.contains($0) }!
        var attributes = [MarkupAttribute("Id", id), MarkupAttribute("Type", base + type), MarkupAttribute("Target", target)]
        if external { attributes.append(MarkupAttribute("TargetMode", "External")) }
        let prefix = tree.root.name.hasSuffix(":Relationships") ? String(tree.root.name.dropLast("Relationships".count)) : ""
        let element = MarkupElement(prefix + "Relationship", tree.root.namespace, attributes)
        setRoot(tree.root.with(children: tree.root.children + [.element(element)]), of: part)
        return id
    }

    /// 新部件是什么类型，写进 `[Content_Types].xml`：按扩展名（图片）或按部件（编号表）。
    mutating func declareContentType(_ type: String, extension pathExtension: String? = nil, part: String? = nil) throws {
        let name = "[Content_Types].xml"
        if trees[name] == nil { trees[name] = try MarkupTree(package.data(name)) }
        guard let root = trees[name]?.root else { throw WordEditError.unsupportedPlace }
        let prefix = root.name.hasSuffix(":Types") ? String(root.name.dropLast("Types".count)) : ""
        if let pathExtension {
            if root.elements.contains(where: { $0.local == "Default" && $0["Extension"]?.lowercased() == pathExtension.lowercased() }) { return }
            let element = MarkupElement(prefix + "Default", root.namespace, [MarkupAttribute("Extension", pathExtension), MarkupAttribute("ContentType", type)])
            // Default 都排在 Override 前面：有的软件按顺序读。
            setRoot(root.with(children: [.element(element)] + root.children), of: name)
        } else if let part {
            let element = MarkupElement(prefix + "Override", root.namespace, [MarkupAttribute("PartName", "/" + part), MarkupAttribute("ContentType", type)])
            setRoot(root.with(children: root.children + [.element(element)]), of: name)
        }
    }

    // MARK: - 写回去

    /// 写成一份新的 .docx，并核对过（设计第十节第 3 条）：没动的部件逐字节不变；动过的换系统自带的 XML 解析器重新读一遍，
    /// 读出来的内容和正在改的这一份一样。对不上就抛错，原文件不动。
    public func encoded() throws -> Data {
        guard !changed.isEmpty || !added.isEmpty else { return package.zip.data }
        let replaced = Dictionary(uniqueKeysWithValues: changed.compactMap { part in
            package.has(part) ? trees[part].map { (part, $0.data()) } : nil
        })
        let new = added + changed.sorted().compactMap { part in
            package.has(part) ? nil : trees[part].map { OPCPackage.NewPart(name: part, data: $0.data()) }
        }
        let data = try package.rewritten(replacing: replaced, adding: new)
        try package.verify(data, replacing: replaced, adding: new)
        guard try DocxReader.read(data).hasSameContent(as: model()) else { throw WordEditError.verificationFailed }
        return data
    }

    /// AI 读到的、存盘时核对的内容：都从正在改的这一份来。`names` 让同一段话前后几次的编号不变。
    public func model(names: WordBlockNames? = nil) throws -> DocumentModel {
        let parts = EditedWordParts(self)
        guard let body = try parts.read(main).child("body") else { throw WordReadError.invalidDocument }
        return try WordDocumentReader(package: parts, main: main, names: names).model(body)
    }
}

extension OPCPackage {
    static func partName(_ target: String, from source: String) -> String {
        if target.hasPrefix("/") { return String(target.dropFirst()) }
        guard let slash = source.lastIndex(of: "/") else { return target }
        return String(source[...slash]) + target
    }
}

public enum WordEditError: Error, Equatable, LocalizedError {
    case locked(WordFile.Lock)
    /// 那一段已经不在了（界面和文档没对上）。
    case missingParagraph
    /// 这里做不了：内容控件锁着、表格结构不规则……
    case unsupportedPlace
    case unsupportedImage
    /// 一次贴太多。
    case tooMuch
    case verificationFailed

    public var errorDescription: String? {
        switch self {
        case .locked(let lock): lock.message
        case .missingParagraph: String(localized: "That part of the document has changed. Try again.")
        case .unsupportedPlace: String(localized: "SkyFolio can’t change this part of the document. Nothing was changed.")
        case .unsupportedImage: String(localized: "Word documents take PNG, JPEG, GIF, BMP or TIFF pictures.")
        case .tooMuch: String(localized: "That’s too much to paste at once. Nothing was changed. Paste it in smaller parts, or open the file it came from.")
        case .verificationFailed: String(localized: "The saved document didn’t match your edits, so the original file was left as it was.")
        }
    }
}

/// 每一段、每张表在 AI 那边叫什么（b12、t1）。打开时按顺序编，之后同一段话一直是这个编号，新加的往后编：
/// AI 读完再改，中间用户插了一段，它手里的编号也不会错位。
public final class WordBlockNames: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [Int: String] = [:]
    private var elements: [String: Int] = [:]
    private var counts: [String: Int] = [:]

    public init() {}

    func name(of element: Int, kind: DocumentBlock.Kind) -> String {
        lock.withLock {
            if let known = names[element] { return known }
            counts[kind.prefix, default: 0] += 1
            let name = kind.prefix + String(counts[kind.prefix, default: 0])
            names[element] = name
            elements[name] = element
            return name
        }
    }

    public func element(named name: String) -> Int? { lock.withLock { elements[name.lowercased()] } }
    public func name(of element: Int) -> String? { lock.withLock { names[element] } }
}

/// 从正在改的树里取部件，给 WordDocumentReader 读。没读进树里的（批注……）还从原文件取。
final class EditedWordParts: WordParts {
    private let file: WordFile
    private let original: WordPackage

    init(_ file: WordFile) {
        self.file = file
        original = WordPackage(file.package)
    }

    func relationships(of part: String) throws -> [Relationship] {
        part == file.main ? file.currentRelationships : try original.relationships(of: part)
    }

    func read(_ path: String) throws -> WordElement {
        guard let root = file.trees[path]?.root else { return try original.read(path) }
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
