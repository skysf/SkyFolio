import Foundation
import SkyDocs

final class WordAnnotations {
    private struct Reference: Hashable {
        let kind: DocumentAnnotation.Kind
        let source: String
    }

    private struct AnchorSet {
        var order: [String] = []
        var visited: Set<String> = []
        mutating func add(_ id: String) {
            if visited.insert(id).inserted { order.append(id) }
        }
    }

    private var ids: [Reference: String] = [:]
    private var references: [Reference] = []
    private var anchors: [Reference: AnchorSet] = [:]
    private var revisions: [DocumentAnnotation] = []
    private var counts: [DocumentAnnotation.Kind: Int] = [:]

    @discardableResult
    func anchor(_ raw: String, kind: DocumentAnnotation.Kind, block: String) -> String {
        let key = Reference(kind: kind, source: raw)
        anchors[key, default: AnchorSet()].add(block)
        if let id = ids[key] { return id }
        let prefix: String = switch kind {
        case .footnotes: "f"
        case .endnotes: "e"
        case .comments: "c"
        case .revisions: "r"
        case .notes: "n"
        }
        counts[kind, default: 0] += 1
        let id = "\(prefix)\(counts[kind, default: 0])"
        ids[key] = id
        references.append(key)
        return id
    }

    func revision(_ change: String, node: WordElement, text: String, block: String?) {
        revisions.append(DocumentAnnotation(id: "r\(revisions.count + 1)", kind: .revisions, text: text,
                                            anchors: block.map { [$0] } ?? [], author: node["author"], date: node["date"], change: change))
    }

    func materialize(_ parts: [DocumentAnnotation.Kind: WordElement], unreadable: inout Set<String>) -> [DocumentAnnotation] {
        var definitions: [Reference: WordElement] = [:]
        for (kind, node) in parts {
            let type = switch kind {
            case .footnotes: "footnote"
            case .endnotes: "endnote"
            case .comments: "comment"
            case .revisions, .notes: ""
            }
            for entry in node.wordChildren(type) {
                if let id = entry["id"] {
                    definitions[Reference(kind: kind, source: id)] = entry
                }
            }
        }
        var notes: [DocumentAnnotation] = []
        for reference in references {
            guard let id = ids[reference] else { continue }
            let node = definitions[reference]
            if node == nil { unreadable.insert("missing \(reference.kind.rawValue) part or entry") }
            notes.append(DocumentAnnotation(id: id, kind: reference.kind,
                                            text: node?.literalText(accepted: true) ?? "[Missing annotation]",
                                            anchors: anchors[reference]?.order ?? [], author: node?["author"], date: node?["date"]))
        }
        return notes + revisions
    }
}
