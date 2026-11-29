import Foundation

enum MCPDocumentTools {
    static let document = MCPSchema.string(
        "Open document name or path from get_status. Omit to use the last document you used, the front document or the only open document.")

    static func definition(for tool: MCPToolName) -> MCPToolDefinition {
        switch tool {
        case .describeDocument:
            return MCPToolDefinition(
                .describeDocument, title: "Describe document",
                description: """
                    Gives the title, heading hierarchy with block ids and source lines, table dimensions, annotation \
                    counts, and unreadable content types in an open document. Use it before reading a long document.
                    """,
                input: MCPSchema.object(["document": document]), readOnly: true)
        case .readDocument:
            return MCPToolDefinition(
                .readDocument, title: "Read document",
                description: """
                    Reads document text with stable block ids for the open version. Use section to include its \
                    subsections, from/to for an inclusive block range, or table to get the cells and merges. Every page \
                    has about 20,000 characters. Pass the returned next with the same selection and include options \
                    to continue; for tables pass next_row as start_row. Use a table's block id with from/to to read \
                    its text if any cells were truncated. Merged coordinates and start_row are zero-based.
                    """,
                input: MCPSchema.object([
                    "document": document,
                    "section": MCPSchema.string("Heading block id or unambiguous heading text."),
                    "from": MCPSchema.string("First block id. Defaults to the start."),
                    "to": MCPSchema.string("Last block id. Defaults to the end."),
                    "table": MCPSchema.string("Table id, e.g. t1. Use on its own."),
                    "start_row": MCPSchema.integer("Zero-based table row to start at.", minimum: 0),
                    "include": MCPSchema.array(of: MCPSchema.string("Annotation kind",
                        oneOf: ["footnotes", "endnotes", "comments", "revisions"]), "Optional annotations anchored to the selection."),
                    "next": MCPSchema.string("Continuation cursor from the preceding page.")
                ]), readOnly: true)
        case .findInDocument:
            return MCPToolDefinition(
                .findInDocument, title: "Find in document",
                description: """
                    Finds text in an open document or across all open documents if document is omitted. Returns \
                    up to 100 excerpts with file paths and block ids. Matching is case-insensitive by default.
                    """,
                input: MCPSchema.object([
                    "document": document,
                    "query": MCPSchema.string("Text to find."),
                    "case_sensitive": MCPSchema.boolean("Match the query exactly, including case."),
                    "limit": MCPSchema.integer("Maximum matches. Default 100.", minimum: 1, maximum: 100)
                ], required: ["query"]), readOnly: true)
        default:
            preconditionFailure("\(tool) is not a document tool")
        }
    }
}
