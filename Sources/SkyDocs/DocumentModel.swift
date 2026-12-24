import Foundation

public struct DocumentTable: Sendable {
    public struct Merge: Sendable, Equatable {
        public let row: Int, column: Int, rows: Int, columns: Int
        public init(row: Int, column: Int, rows: Int, columns: Int) {
            self.row = row
            self.column = column
            self.rows = rows
            self.columns = columns
        }
    }

    public let rows: [[String]]
    public let columns: Int
    public let headerRows: Int
    public let merged: [Merge]

    public init(rows: [[String]], headerRows: Int = 0, merged: [Merge] = []) {
        self.rows = rows
        columns = rows.map(\.count).max() ?? 0
        self.headerRows = headerRows
        self.merged = merged
    }
}

public struct DocumentBlock: Sendable {
    public enum Kind: String, Sendable {
        case heading, paragraph, code, rule, metadata, table, image, header, footer, pageBreak, unsupported
        /// PPT 的一页，下面跟着这一页上的内容。
        case slide

        public var prefix: String {
            switch self {
            case .table: "t"
            case .image: "i"
            case .slide: "s"
            default: "b"
            }
        }
    }

    public let id: String
    public let kind: Kind
    public let text: String
    public let markdown: String
    public let lines: ClosedRange<Int>?
    public let level: Int?
    public let table: DocumentTable?
    /// PPT 里它在哪个形状上（`x3 title “Title 1”`），挪、删形状时用前面的编号。
    public let shape: String?

    public init(id: String, kind: Kind, text: String, markdown: String? = nil, lines: ClosedRange<Int>? = nil,
                level: Int? = nil, table: DocumentTable? = nil, shape: String? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.markdown = markdown ?? text
        self.lines = lines
        self.level = level
        self.table = table
        self.shape = shape
    }
}

public struct DocumentAnnotation: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case footnotes, endnotes, comments, revisions
        /// PPT 每一页的演讲者备注。
        case notes
    }

    public let id: String
    public let kind: Kind
    public let text: String
    public let anchors: [String]
    public let author: String?
    public let date: String?
    public let change: String?

    public init(id: String, kind: Kind, text: String, anchors: [String], author: String? = nil,
                date: String? = nil, change: String? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.anchors = anchors
        self.author = author
        self.date = date
        self.change = change
    }
}

public struct DocumentModel: Sendable {
    public let blocks: [DocumentBlock]
    public let annotations: [DocumentAnnotation]
    public let unreadable: [String]
    private let indices: [String: Int]

    public init(blocks: [DocumentBlock], annotations: [DocumentAnnotation] = [], unreadable: [String] = []) {
        self.blocks = blocks
        self.annotations = annotations
        self.unreadable = unreadable
        indices = Dictionary(uniqueKeysWithValues: blocks.enumerated().map { ($0.element.id, $0.offset) })
    }

    public var title: String? { blocks.first { $0.kind == .heading && !$0.text.isEmpty }?.text }

    public func index(of id: String) -> Int? { indices[id.lowercased()] }

    /// 到下一个同级或上级标题为止，包含子章节。
    public func section(at index: Int) -> Range<Int> {
        guard let level = blocks[index].level else { return index..<(index + 1) }
        let end = blocks[(index + 1)...].firstIndex { ($0.level ?? Int.max) <= level || $0.kind == .header || $0.kind == .footer } ?? blocks.count
        return index..<end
    }
}

/// 先给容器编号，再填内容，避免子块回调比父容器早结束时打乱文档顺序。
public struct DocumentBuilder {
    private var slots: [(id: String, kind: DocumentBlock.Kind, block: DocumentBlock?)] = []
    private var counts: [String: Int] = [:]

    public init() {}

    /// `id` 不给就按先后编号。
    public mutating func reserve(_ kind: DocumentBlock.Kind, id: String? = nil) -> Int {
        counts[kind.prefix, default: 0] += 1
        slots.append((id ?? "\(kind.prefix)\(counts[kind.prefix, default: 0])", kind, nil))
        return slots.count - 1
    }

    public var count: Int { slots.count }

    public func id(at slot: Int) -> String { slots[slot].id }

    public mutating func fill(_ slot: Int, text: String, markdown: String? = nil, lines: ClosedRange<Int>? = nil,
                              level: Int? = nil, table: DocumentTable? = nil) {
        let (id, kind, _) = slots[slot]
        slots[slot].block = DocumentBlock(id: id, kind: kind, text: text, markdown: markdown, lines: lines, level: level, table: table)
    }

    public func finish(annotations: [DocumentAnnotation] = [], unreadable: [String] = []) -> DocumentModel {
        DocumentModel(blocks: slots.compactMap(\.block), annotations: annotations, unreadable: unreadable)
    }
}
