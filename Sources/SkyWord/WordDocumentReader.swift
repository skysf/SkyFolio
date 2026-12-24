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

    private let package: any WordParts
    private let names: WordBlockNames?
    private let relationships: [Relationship]
    private let styles: WordStyles
    private var numbering: WordNumbering
    private let notes: [DocumentAnnotation.Kind: WordElement]
    let annotations = WordAnnotations()
    var builder = DocumentBuilder()
    var unreadable: Set<String> = []
    private var outstandingParagraph: (slot: Int, text: Text, level: Int?)?

    init(package: any WordParts, main: String, names: WordBlockNames? = nil) throws {
        self.package = package
        self.names = names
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
            let slot = reserve(type, for: root)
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
                let slot = reserve(.unsupported, for: node)
                builder.fill(slot, text: unsupported("Word equation"))
            }
            guard node.isWord else { continue }
            switch node.name {
            case "p":
                try paragraph(node, story: story)
            case "tbl":
                flushParagraph()
                let slot = reserve(.table, for: node)
                let table = try table(node, block: builder.id(at: slot), story: story)
                let text = table.rows.map { $0.joined(separator: " | ") }.joined(separator: "\n")
                builder.fill(slot, text: text, markdown: tableMarkdown(table), table: table)
            case "sdt":
                if let content = node.child("sdtContent") { try appendBlocks(content, story: story) }
            case "customXml":
                try appendBlocks(node, story: story)
            case "ins", "moveTo":
                flushParagraph()
                let first = builder.count
                // 插入修订指向实际插入的块。移除的文本留在修订里，正文不增设空块。
                try appendBlocks(node, story: story)
                if let change = Self.change(for: node.name) {
                    annotations.revision(change, node: node, text: node.literalText(accepted: true),
                                         block: first < builder.count ? builder.id(at: first) : lastBlockID)
                }
            case "del", "moveFrom":
                flushParagraph()
                if let change = Self.change(for: node.name) {
                    annotations.revision(change, node: node, text: node.literalText(), block: lastBlockID)
                }
                commentsInsideRemoved(node, block: lastBlockID, story: story)
            case "altChunk":
                flushParagraph()
                let slot = reserve(.unsupported, for: node)
                builder.fill(slot, text: unsupported("embedded external or alternate content"))
            case "commentRangeStart", "commentRangeEnd":
                applyCommentMarkup(node, block: nil, story: story)
            default: break
            }
        }
    }

    /// 占一个块。正在改的文档里，同一段话前后几次读出来是同一个编号（WordBlockNames）。
    func reserve(_ kind: DocumentBlock.Kind, for node: WordElement) -> Int {
        guard let names, let source = node.source else { return builder.reserve(kind) }
        return builder.reserve(kind, id: names.name(of: source, kind: kind))
    }

    private var lastBlockID: String? {
        builder.count > 0 ? builder.id(at: builder.count - 1) : nil
    }

    private func paragraph(_ node: WordElement, story: Story) throws {
        let properties = paragraphProperties(node)
        let level = properties.outline.flatMap { (0...8).contains($0) ? $0 + 1 : nil }
        let prior = outstandingParagraph
        let slot = prior?.slot ?? reserve(level == nil ? .paragraph : .heading, for: node)
        let paragraph = try paragraphContent(node, properties: properties, initial: prior?.text,
                                             block: builder.id(at: slot), story: story)
        outstandingParagraph = (slot, paragraph.text, prior == nil ? level : prior?.level)
        if !paragraph.joinsNext { flushParagraph() }
    }

    func paragraphProperties(_ node: WordElement) -> WordStyles.Properties {
        styles.properties(node.child("pPr"))
    }

    func paragraphContent(_ node: WordElement, properties: WordStyles.Properties, initial: Text?, block: String,
                          story: Story) throws -> (text: Text, joinsNext: Bool) {
        var text = initial ?? Text(numbering.prefix(properties))
        text.append(try contents(node, block: block, story: story))
        let pPr = node.child("pPr")
        if let change = pPr?.child("pPrChange") {
            annotations.revision("paragraph_format", node: change, text: text.plain, block: block)
        }
        let mark = pPr?.child("rPr")
        if let insert = mark?.child("ins") { annotations.revision("paragraph_insertion", node: insert, text: "", block: block) }
        if let delete = mark?.child("del") {
            // 删掉段落标记时，Word 的最终文本接到下一段。
            annotations.revision("paragraph_deletion", node: delete, text: "", block: block)
            return (text, true)
        }
        return (text, false)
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
