import Foundation
import SkyDocs
import SkyOPC

public enum WordReadError: Error, LocalizedError {
    case invalidDocument, passwordProtected, legacyFormat

    public var errorDescription: String? {
        switch self {
        case .invalidDocument: String(localized: "This file is damaged or isn’t a Word Open XML document.")
        case .passwordProtected: String(localized: "This Word document is password-protected. SkyFolio can’t open protected files yet.")
        case .legacyFormat: String(localized: "This is an old-style Word file. Save it as .docx in Word first.")
        }
    }
}

public enum DocxReader {
    public static let byteLimit = 64 * 1024 * 1024

    public static func read(_ data: Data) throws -> DocumentModel {
        guard data.count <= byteLimit else { throw DocumentReadError.tooLarge }
        do {
            let package = try WordPackage(data)
            let relationships = try package.relationships(of: "")
            guard let path = relationships.first(where: { !$0.isExternal && $0.hasType("officeDocument") })?.target else {
                throw WordReadError.invalidDocument
            }
            let root = try package.read(path)
            guard root.isWord, root.name == "document", let body = root.child("body") else {
                throw WordReadError.invalidDocument
            }
            return try WordDocumentReader(package: package, main: path).model(body)
        } catch PackageError.passwordProtected { throw WordReadError.passwordProtected }
        catch PackageError.legacyOLE { throw WordReadError.legacyFormat }
        catch PackageError.partLimit { throw DocumentReadError.tooLarge }
        catch is PackageError { throw WordReadError.invalidDocument }
    }
}

/// 读取器从哪取部件：文件里的字节（`WordPackage`），或者正在改的这一份（`EditedWordParts`）。
protocol WordParts: AnyObject {
    func relationships(of part: String) throws -> [Relationship]
    func read(_ path: String) throws -> WordElement
    func checkTime() throws
}

final class WordPackage: WordParts {
    private static let partLimit = 16 * 1024 * 1024
    private let package: OPCPackage
    private let deadline = ContinuousClock.now + .seconds(10)
    private var remainingBytes = 32 * 1024 * 1024
    private var remainingParts = 256
    private var relationshipsByPart: [String: [Relationship]] = [:]

    convenience init(_ bytes: Data) throws {
        self.init(try OPCPackage(data: bytes))
    }

    init(_ package: OPCPackage) {
        self.package = package
    }

    func relationships(of part: String) throws -> [Relationship] {
        if let cached = relationshipsByPart[part] { return cached }
        let name = OPCPackage.relationshipsPart(for: part)
        guard package.has(name) else { return [] }
        try charge(name)
        let result = try package.relationships(of: part, maxBytes: Self.partLimit, limits: limits)
        relationshipsByPart[part] = result
        return result
    }

    func read(_ path: String) throws -> WordElement {
        try charge(path)
        let collector = WordTreeCollector()
        let xml = try package.data(path, maxBytes: Self.partLimit)
        try XMLScanner.scan(xml, part: path, handler: collector, limits: limits)
        guard let root = collector.root else { throw WordReadError.invalidDocument }
        return root
    }

    func checkTime() throws {
        guard ContinuousClock.now <= deadline else { throw DocumentReadError.tooLarge }
    }

    private var limits: XMLScanner.Limits {
        .init(depth: 128, events: 450_000, textBytes: Self.partLimit, deadline: deadline)
    }

    private func charge(_ path: String) throws {
        guard let entry = package.entry(path) else { throw PackageError.missingPart(path) }
        guard entry.uncompressedSize <= remainingBytes, remainingParts > 0, ContinuousClock.now <= deadline else {
            throw DocumentReadError.tooLarge
        }
        remainingBytes -= entry.uncompressedSize
        remainingParts -= 1
    }
}

enum WordNamespaces {
    static let word: Set<String> = [
        "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
        "http://purl.oclc.org/ooxml/wordprocessingml/main"
    ]
    static let math: Set<String> = [
        "http://schemas.openxmlformats.org/officeDocument/2006/math", "http://purl.oclc.org/ooxml/officeDocument/math"
    ]
    static let drawing: Set<String> = [
        "http://schemas.openxmlformats.org/drawingml/2006/main", "http://purl.oclc.org/ooxml/drawingml/main",
        "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing", "http://purl.oclc.org/ooxml/drawingml/wordprocessingDrawing",
        "http://schemas.openxmlformats.org/drawingml/2006/picture", "http://purl.oclc.org/ooxml/drawingml/picture",
        "http://schemas.openxmlformats.org/drawingml/2006/chart", "http://purl.oclc.org/ooxml/drawingml/chart",
        "http://schemas.openxmlformats.org/drawingml/2006/diagram", "http://purl.oclc.org/ooxml/drawingml/diagram",
        "http://schemas.microsoft.com/office/word/2010/wordprocessingShape",
        "urn:schemas-microsoft-com:vml", "urn:schemas-microsoft-com:office:office"
    ]
}

final class WordElement {
    let name: String
    let namespace: String
    let attributes: [String: String]
    /// 正在改的文档里它是哪个元素（MarkupElement.id）；从文件字节读出来的没有。
    let source: Int?
    var children: [WordElement] = []
    var text = ""

    init(_ name: String, namespace: String, attributes: [String: String], source: Int? = nil) {
        self.name = name
        self.namespace = namespace
        self.attributes = attributes
        self.source = source
    }

    var isWord: Bool { WordNamespaces.word.contains(namespace) }
    subscript(_ attribute: String) -> String? { attributes["w:" + attribute] }
    var val: String? { self["val"] }

    func child(_ name: String) -> WordElement? { children.first { $0.isWord && $0.name == name } }
    func wordChildren(_ name: String) -> [WordElement] { children.filter { $0.isWord && $0.name == name } }

    static func onOff(_ value: String) -> Bool { !["false", "off", "0"].contains(value) }

    func firstDescendant(where matches: (WordElement) -> Bool) -> WordElement? {
        if matches(self) { return self }
        for child in children {
            if let found = child.firstDescendant(where: matches) { return found }
        }
        return nil
    }

    func forEachDescendant(where matches: (WordElement) -> Bool, _ visit: (WordElement) throws -> Void) rethrows {
        if matches(self) { try visit(self); return }
        for child in children { try child.forEachDescendant(where: matches, visit) }
    }

    /// 修订或附注可能包含多个 run。按文档次序取直接文字，并保留制表和换行。
    func literalText(accepted: Bool = false) -> String {
        if isWord {
            switch name {
            case "t": return text
            case "delText": return accepted ? "" : text
            case "del" where accepted, "moveFrom" where accepted: return ""
            case "tab": return "\t"
            case "br", "cr": return "\n"
            case "pPr", "rPr", "instrText", "delInstrText": return ""
            default: break
            }
        }
        let blocks = children.contains { $0.isWord && ["p", "tbl", "tc", "tr"].contains($0.name) }
        let separator = blocks ? "\n" : ""
        return children.map { $0.literalText(accepted: accepted) }.filter { !$0.isEmpty }.joined(separator: separator)
    }
}

private final class WordTreeCollector: XMLScanHandler {
    private var stack: [WordElement] = []
    private(set) var root: WordElement?
    let otherNamespaces = WordNamespaces.word.union(WordNamespaces.math).union(WordNamespaces.drawing)
    let attributePrefixes = Dictionary(uniqueKeysWithValues: WordNamespaces.word.map { ($0, "w") })

    func start(_ element: String, namespace: String, attributes: [String: String]) {
        let node = WordElement(element, namespace: namespace, attributes: attributes)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }

    func end(_ element: String, namespace: String, text: String) {
        stack.removeLast().text = text
    }
}
