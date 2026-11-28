import Foundation
import SkyDocs
import SkyOPC

final class WordDocumentReader {
    struct Text {
        var plain = ""
        var markdown = ""

        init(_ value: String = "") { plain = value; markdown = value }

        mutating func append(_ other: Text) {
            plain += other.plain
            markdown += other.markdown
        }
    }

    final class Story {
        let links: [String: Relationship]
        var activeComments: Set<String> = []
        init(relationships: [Relationship]) {
            links = Dictionary(relationships.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    private let package: WordPackage
    private let relationships: [Relationship]
    private let styles: WordStyles
    private var numbering: WordNumbering
    private let notes: [DocumentAnnotation.Kind: WordElement]
    let annotations = WordAnnotations()
    var builder = DocumentBuilder()
    var unreadable: Set<String> = []
    private var outstandingParagraph: (slot: Int, text: Text, level: Int?)?

    init(package: WordPackage, main: String) throws {
        self.package = package
        let links = try package.relationships(of: main)
        relationships = links
        func read(_ type: String) throws -> WordElement? {
            guard let part = links.first(where: { !$0.isExternal && $0.hasType(type) }) else { return nil }
            return try package.read(part.target)
        }
        styles = WordStyles(try read("styles"))
        numbering = WordNumbering(try read("numbering"))
        var notes: [DocumentAnnotation.Kind: WordElement] = [:]
        for kind in [DocumentAnnotation.Kind.footnotes, .endnotes, .comments] {
            notes[kind] = try read(kind.rawValue)
        }
        self.notes = notes
    }

    func model(_ body: WordElement) throws -> DocumentModel {
        try appendBlocks(body, story: Story(relationships: relationships))
        flushParagraph()
        var stories: Set<String> = []
        for relationship in relationships where !relationship.isExternal {
            let type: DocumentBlock.Kind
            if relationship.hasType("header") { type = .header }
            else if relationship.hasType("footer") { type = .footer }
            else { continue }
            guard stories.insert(relationship.target).inserted else { continue }
            let root = try package.read(relationship.target)
            let story = Story(relationships: try package.relationships(of: relationship.target))
            let slot = builder.reserve(type)
            let text = try cellText(root, block: builder.id(at: slot), story: story)
            builder.fill(slot, text: text)
        }
        let notes = annotations.materialize(notes, unreadable: &unreadable)
        return builder.finish(annotations: notes, unreadable: unreadable.sorted())
    }

    private func appendBlocks(_ container: WordElement, story: Story) throws {
        for node in container.children {
            try checkTime()
            if WordNamespaces.math.contains(node.namespace) {
                flushParagraph()
                let slot = builder.reserve(.unsupported)
                builder.fill(slot, text: unsupported("Word equation"))
            }
            guard node.isWord else { continue }
            switch node.name {
            case "p":
                try paragraph(node, story: story)
            case "tbl":
                flushParagraph()
                let slot = builder.reserve(.table)
                let table = try table(node, block: builder.id(at: slot), story: story)
                let text = table.rows.map { $0.joined(separator: " | ") }.joined(separator: "\n")
                builder.fill(slot, text: text, markdown: tableMarkdown(table), table: table)
            case "sdt":
                if let content = node.child("sdtContent") { try appendBlocks(content, story: story) }
            case "customXml", "ins", "moveTo":
                if let change = Self.change(for: node.name) {
                    let slot = builder.reserve(.paragraph)
                    annotations.revision(change, node: node, text: node.literalText(), block: builder.id(at: slot))
                    builder.fill(slot, text: "")
                }
                try appendBlocks(node, story: story)
            case "del", "moveFrom":
                let slot = builder.reserve(.paragraph)
                annotations.revision(Self.change(for: node.name)!, node: node, text: node.literalText(), block: builder.id(at: slot))
                builder.fill(slot, text: "")
            case "altChunk":
                flushParagraph()
                let slot = builder.reserve(.unsupported)
                builder.fill(slot, text: unsupported("embedded external or alternate content"))
            case "commentRangeStart", "commentRangeEnd":
                if let id = node["id"] {
                    if node.name == "commentRangeStart" { story.activeComments.insert(id) }
                    else { story.activeComments.remove(id) }
                }
            default: break
            }
        }
    }

    private func paragraph(_ node: WordElement, story: Story) throws {
        let pPr = node.child("pPr")
        let properties = styles.properties(pPr)
        let level = properties.outline.flatMap { (0...8).contains($0) ? $0 + 1 : nil }
        let prior = outstandingParagraph
        let slot = prior?.slot ?? builder.reserve(level == nil ? .paragraph : .heading)
        let id = builder.id(at: slot)
        var text = prior?.text ?? Text(numbering.prefix(properties))
        text.append(try contents(node, block: id, story: story))
        let levelForBlock = prior == nil ? level : prior?.level
        if let change = pPr?.child("pPrChange") {
            annotations.revision("paragraph_format", node: change, text: text.plain, block: id)
        }
        let mark = pPr?.child("rPr")
        if let insert = mark?.child("ins") { annotations.revision("paragraph_insertion", node: insert, text: "", block: id) }
        if let delete = mark?.child("del") {
            // 删掉段落标记时，Word 的最终文本接到下一段。
            annotations.revision("paragraph_deletion", node: delete, text: "", block: id)
            outstandingParagraph = (slot, text, levelForBlock)
        } else {
            outstandingParagraph = (slot, text, levelForBlock)
            flushParagraph()
        }
    }

    private func flushParagraph() {
        guard let paragraph = outstandingParagraph else { return }
        let heading = paragraph.level.map { String(repeating: "#", count: $0) + " " } ?? ""
        builder.fill(paragraph.slot, text: paragraph.text.plain, markdown: heading + paragraph.text.markdown, level: paragraph.level)
        outstandingParagraph = nil
    }

    func checkTime() throws { try package.checkTime() }

    func contents(_ node: WordElement, block: String, story: Story) throws -> Text {
        guard story.activeComments.count <= 128 else { throw DocumentReadError.tooLarge }
        for comment in story.activeComments.sorted() { annotations.anchor(comment, kind: .comments, block: block) }
        return try inlineChildren(node, block: block, story: story)
    }

    func unsupported(_ kind: String) -> String {
        unreadable.insert(kind)
        return "[Unreadable: \(kind)]"
    }

    static func change(for element: String) -> String? {
        switch element {
        case "ins": "insertion"
        case "del": "deletion"
        case "moveFrom": "move_from"
        case "moveTo": "move_to"
        default: nil
        }
    }
}
