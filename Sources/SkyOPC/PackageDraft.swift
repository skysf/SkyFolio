import Foundation
import SkyZip

/// 一份正在改的 Office 包：哪些部件改了、加了、不要了，部件之间的关系和类型登记跟着变。值类型，旧的那份照样完整。
///
/// 存盘时没动过的条目连压缩字节一起照抄；动过的重新读一遍核对（SystemMarkup）。
public struct PackageDraft: Sendable {
    public enum Issue: Error, Equatable, Sendable {
        case missingPart(String)
        /// 写出来的读回来对不上。
        case mismatch(String)
    }

    public let package: OPCPackage
    private var trees: [String: MarkupTree] = [:]
    /// 打开时的样子：和现在的共用没动过的元素，不多占地方。
    private var originals: [String: MarkupElement] = [:]
    private var changed: Set<String> = []
    private var binaries: [String: Data] = [:]
    /// 新部件按加入的先后写，每次写出来都一样。
    private var addedOrder: [String] = []

    public init(_ package: OPCPackage) { self.package = package }

    public var isUntouched: Bool { changed.isEmpty && binaries.isEmpty }
    /// 和打开时不一样的部件，新加的也算。
    public var changedParts: Set<String> { changed }
    /// 读进来的部件，关系文件不算。
    public var loadedParts: [String] { trees.keys.filter { !$0.hasSuffix(".rels") }.sorted() }

    // MARK: - 部件

    public func has(_ part: String) -> Bool { trees[part] != nil || binaries[part] != nil || package.has(part) }

    /// 读进来（只读一次）。打开时把要用的部件都读好，后面取就不用再碰压缩包。
    public mutating func load(_ part: String, maxBytes: Int = 16 * 1024 * 1024) throws {
        guard trees[part] == nil else { return }
        let tree = try MarkupTree(package.data(part, maxBytes: maxBytes))
        trees[part] = tree
        originals[part] = tree.root
    }

    public func root(_ part: String) -> MarkupElement? { trees[part]?.root }

    public mutating func setRoot(_ root: MarkupElement, of part: String) {
        guard trees[part]?.root !== root else { return }
        trees[part]?.root = root
        changed.insert(part)
    }

    public mutating func add(_ tree: MarkupTree, as part: String) {
        trees[part] = tree
        changed.insert(part)
        if !package.has(part), !addedOrder.contains(part) { addedOrder.append(part) }
    }

    public mutating func add(_ data: Data, as part: String) {
        binaries[part] = data
        if !addedOrder.contains(part) { addedOrder.append(part) }
    }

    /// 某个部件现在的字节，新加的、改过的也算。
    public func data(_ part: String, maxBytes: Int = 64 * 1024 * 1024) -> Data? {
        binaries[part] ?? (changed.contains(part) ? trees[part]?.data() : nil) ?? (try? package.data(part, maxBytes: maxBytes))
    }

    /// `slides/slide` + `xml` → 还没人用的 `slides/slide12.xml`。
    public func newPartName(_ stem: String, _ pathExtension: String) -> String {
        let taken = Set((Array(trees.keys) + Array(binaries.keys)).map { $0.lowercased() })
        return (1...).lazy.map { "\(stem)\($0).\(pathExtension)" }.first { !package.has($0) && !taken.contains($0.lowercased()) }!
    }

    // MARK: - 关系

    public func relationships(of part: String) -> [Relationship] {
        let name = OPCPackage.relationshipsPart(for: part)
        guard let tree = trees[name] else { return ((try? package.relationships(of: part)) ?? []).map(actual) }
        return tree.root.elements.compactMap { element in
            guard element.local == "Relationship", let id = element["Id"], let target = element["Target"] else { return nil }
            let external = element["TargetMode"] == "External"
            return actual(Relationship(id: id, type: element["Type"] ?? "", target: external ? target : OPCPackage.resolve(target, from: part), isExternal: external))
        }
    }

    /// 部件名不分大小写：同一张图，有的页写 `Image1.png`、有的写 `image1.png`。一律换成包里真正的那个名字，才认得出是同一个。
    private func actual(_ link: Relationship) -> Relationship {
        guard !link.isExternal, let name = package.entry(link.target)?.name, name != link.target else { return link }
        return Relationship(id: link.id, type: link.type, target: name, isExternal: false)
    }

    /// 严格版的文件关系类型用另一套网址。
    public var isStrict: Bool { ((try? package.relationships(of: "")) ?? []).contains { $0.type.hasPrefix("http://purl.oclc.org/") } }

    /// 连上一个部件（`target` 是部件名）或网址，返回关系编号。同一个网址不重复登记。
    public mutating func connect(_ part: String, to target: String, type: String, external: Bool = false) throws -> String {
        let name = OPCPackage.relationshipsPart(for: part)
        if trees[name] == nil {
            if package.has(name) { try load(name) }
            else { add(try MarkupTree(Self.noRelationships), as: name) }
        }
        guard let root = root(name) else { throw Issue.missingPart(name) }
        let known = relationships(of: part)
        if external, let same = known.first(where: { $0.isExternal && $0.target == target && $0.hasType(type) }) { return same.id }
        let base = isStrict ? "http://purl.oclc.org/ooxml/officeDocument/relationships/" : "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
        let used = Set(known.map(\.id))
        let id = (1...).lazy.map { "rId\($0)" }.first { !used.contains($0) }!
        var attributes = [MarkupAttribute("Id", id), MarkupAttribute("Type", base + type), MarkupAttribute("Target", external ? target : Self.relativePath(to: target, from: part))]
        if external { attributes.append(MarkupAttribute("TargetMode", "External")) }
        let prefix = root.name.hasSuffix(":Relationships") ? String(root.name.dropLast("Relationships".count)) : ""
        setRoot(root.with(children: root.children + [.element(MarkupElement(prefix + "Relationship", root.namespace, attributes))]), of: name)
        return id
    }

    /// 照抄一条关系，编号、种类都不变：复制一整个部件时，里面引用的地方就不用改。
    public mutating func connect(_ part: String, to target: String, like link: Relationship) throws {
        let name = OPCPackage.relationshipsPart(for: part)
        if trees[name] == nil { add(try MarkupTree(Self.noRelationships), as: name) }
        guard let root = root(name) else { throw Issue.missingPart(name) }
        var attributes = [MarkupAttribute("Id", link.id), MarkupAttribute("Type", link.type), MarkupAttribute("Target", link.isExternal ? target : Self.relativePath(to: target, from: part))]
        if link.isExternal { attributes.append(MarkupAttribute("TargetMode", "External")) }
        setRoot(root.with(children: root.children + [.element(MarkupElement("Relationship", root.namespace, attributes))]), of: name)
    }

    private static let noRelationships = Data("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"/>".utf8)

    public mutating func disconnect(_ part: String, _ id: String) throws {
        let name = OPCPackage.relationshipsPart(for: part)
        if trees[name] == nil { try load(name) }
        guard let root = root(name) else { return }
        setRoot(root.with(children: root.children.filter { $0.element?["Id"] != id }), of: name)
    }

    /// 关系里写的是相对来源部件的路径：`ppt/slides/slide1.xml` 到 `ppt/media/a.png` 是 `../media/a.png`。
    static func relativePath(to target: String, from source: String) -> String {
        let from = source.split(separator: "/").dropLast(), to = target.split(separator: "/")
        var shared = 0
        while shared < from.count, shared < to.count - 1, from[from.startIndex + shared] == to[shared] { shared += 1 }
        return (Array(repeating: "..", count: from.count - shared) + to[shared...].map(String.init)).joined(separator: "/")
    }

    // MARK: - 类型登记

    private static let types = "[Content_Types].xml"

    public func contentType(of part: String) -> String? {
        let root = trees[Self.types]?.root ?? (try? MarkupTree(package.data(Self.types)))?.root
        let own = root?.elements.first { $0.local == "Override" && $0["PartName"]?.lowercased() == "/" + part.lowercased() }?["ContentType"]
        let pathExtension = part.lastIndex(of: ".").map { part[part.index(after: $0)...].lowercased() }
        return own ?? root?.elements.first { $0.local == "Default" && $0["Extension"]?.lowercased() == pathExtension }?["ContentType"]
    }

    /// 图片按扩展名登记，XML 部件一个个登记。
    public mutating func declare(_ type: String, for part: String, byExtension: Bool) throws {
        if trees[Self.types] == nil { try load(Self.types) }
        guard let root = root(Self.types) else { throw Issue.missingPart(Self.types) }
        let prefix = root.name.hasSuffix(":Types") ? String(root.name.dropLast("Types".count)) : ""
        if byExtension {
            guard let dot = part.lastIndex(of: ".") else { return }
            let pathExtension = String(part[part.index(after: dot)...])
            if root.elements.contains(where: { $0.local == "Default" && $0["Extension"]?.lowercased() == pathExtension.lowercased() }) { return }
            let element = MarkupElement(prefix + "Default", root.namespace, [MarkupAttribute("Extension", pathExtension), MarkupAttribute("ContentType", type)])
            setRoot(root.with(children: [.element(element)] + root.children), of: Self.types)
        } else {
            let element = MarkupElement(prefix + "Override", root.namespace, [MarkupAttribute("PartName", "/" + part), MarkupAttribute("ContentType", type)])
            // 一个部件只能登记一次。
            let others = root.children.filter { $0.element.map { $0.local == "Override" && $0["PartName"]?.lowercased() == "/" + part.lowercased() } != true }
            setRoot(root.with(children: others + [.element(element)]), of: Self.types)
        }
    }

    // MARK: - 写回去

    /// 从包的根顺着关系能走到的部件。
    private func reachable(_ relationships: (String) -> [Relationship]) -> Set<String> {
        var seen: Set<String> = []
        var next = [""]
        while let part = next.popLast() {
            for relationship in relationships(part) where !relationship.isExternal && seen.insert(relationship.target).inserted { next.append(relationship.target) }
        }
        return seen
    }

    /// 正文里提到的关系编号（`r:id`、`r:embed`……，老式绘图是 `o:relid`）。
    private static func references(in element: MarkupElement, into ids: inout Set<String>) {
        for attribute in element.attributes where attribute.namespace == .relationships || attribute.local == "relid" { ids.insert(attribute.value) }
        for child in element.elements { references(in: child, into: &ids) }
    }

    /// 正文里不再提到的关系拿掉：删了一张图、一个链接，图和网址不能还留在文件里。原来就没人提到的不动；
    /// 自己加的里只看图片和链接，别的（版式、备注页）本来就不写在正文里。
    private mutating func dropUnusedRelationships() throws {
        for part in changed where !part.hasSuffix(".rels") {
            let known = relationships(of: part)
            guard !known.isEmpty, let root = root(part) else { continue }
            var now: Set<String> = [], before: Set<String> = []
            Self.references(in: root, into: &now)
            if let original = originals[part] { Self.references(in: original, into: &before) }
            let old = Set(((try? package.relationships(of: part)) ?? []).map(\.id))
            for link in known where !now.contains(link.id) {
                if before.contains(link.id) || (!old.contains(link.id) && (link.hasType("image") || link.hasType("hyperlink"))) { try disconnect(part, link.id) }
            }
        }
    }

    public func encoded() throws -> Data {
        guard !isUntouched else { return package.zip.data }
        var draft = self
        try draft.dropUnusedRelationships()
        // 删掉一页、一张图，它的内容不能还留在文件里：原来连得上、现在谁也不连的部件一起拿掉。原来就没人连的不动。
        let before = reachable { ((try? package.relationships(of: $0)) ?? []).map(actual) }, after = reachable { draft.relationships(of: $0) }
        let orphans = before.subtracting(after).filter { package.has($0) }
        var removed = Set(orphans)
        for part in orphans where package.has(OPCPackage.relationshipsPart(for: part)) { removed.insert(OPCPackage.relationshipsPart(for: part)) }
        // 加了又撤掉的（没人连着）不写，类型登记里也不能留着。
        let unused = draft.addedOrder.filter { !after.contains(Self.owner(ofRelationships: $0) ?? $0) }
        if !orphans.isEmpty || !unused.isEmpty {
            try draft.load(Self.types)
            if let root = draft.root(Self.types) {
                let gone = Set((orphans + unused).map { "/" + $0.lowercased() })
                draft.setRoot(root.with(children: root.children.filter { node in
                    guard let element = node.element, element.local == "Override", let name = element["PartName"] else { return true }
                    return !gone.contains(name.lowercased())
                }), of: Self.types)
            }
        }
        var replacing: [String: Data] = [:]
        for part in draft.changed where package.has(part) && !removed.contains(part) { replacing[part] = draft.trees[part]?.data() }
        let adding = draft.addedOrder.compactMap { part -> OPCPackage.NewPart? in
            guard !unused.contains(part) else { return nil }
            return (draft.binaries[part] ?? draft.trees[part]?.data()).map { OPCPackage.NewPart(name: part, data: $0) }
        }
        let data = try package.rewritten(replacing: replacing, adding: adding, removing: removed)
        try package.verify(data, replacing: replacing, adding: adding, removing: removed)
        let saved = try OPCPackage(data: data)
        for part in draft.changed where !removed.contains(part) && (replacing[part] != nil || adding.contains { $0.name == part }) {
            guard let root = draft.root(part), SystemMarkup.matches(try saved.data(part), root) else { throw Issue.mismatch(part) }
        }
        // 还连着的部件一个都不能少：清理的时候算错了，宁可不存。
        for part in after where (package.has(part) || draft.addedOrder.contains(part)) && !saved.has(part) { throw Issue.mismatch(part) }
        return data
    }

    /// `ppt/slides/_rels/slide1.xml.rels` 是谁的关系。
    private static func owner(ofRelationships name: String) -> String? {
        guard let range = name.range(of: "_rels/", options: .backwards) else { return nil }
        return String(name[..<range.lowerBound]) + String(name[range.upperBound...].dropLast(".rels".count))
    }
}
