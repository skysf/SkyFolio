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
                    counts, and unreadable content types in an open document. Use it before reading a long document. \
                    In a PDF every page is a heading: Page 1, Page 2 and so on, counted from the start of the file. Pages without \
                    a text layer, such as scans, are listed in unreadable_types. They are not blank: tell the user \
                    SkyFolio can't read them.
                    """,
                input: MCPSchema.object(["document": document]), readOnly: true)
        case .readDocument:
            return MCPToolDefinition(
                .readDocument, title: "Read document",
                description: """
                    Reads document text with stable block ids for the open version. Use section to include its \
                    subsections, from/to for an inclusive block range, or table to get the cells and merges. Each call \
                    returns about 20,000 characters. Pass the returned next with the same selection and include options \
                    to continue; for tables pass next_row as start_row. Use a table's block id with from/to to read \
                    its text if any cells were truncated. Read a PDF by page, e.g. section="Page 3"; its filled-in form \
                    fields are at the end of the page and its notes come with include=["comments"]. A PDF stores \
                    lines, not tables, so columns may arrive out of order. Markdown and Word include edit \
                    fingerprints. Merged coordinates and start_row are zero-based.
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
                    up to 100 excerpts with file paths and block ids. Matching is case-insensitive by default. PDF pages \
                    without a text layer, such as scans, cannot be searched, so no match there proves nothing.
                    """,
                input: MCPSchema.object([
                    "document": document,
                    "query": MCPSchema.string("Text to find."),
                    "case_sensitive": MCPSchema.boolean("Match the query exactly, including case."),
                    "limit": MCPSchema.integer("Maximum matches. Default 100.", minimum: 1, maximum: 100)
                ], required: ["query"]), readOnly: true)
        case .editDocument:
            return MCPToolDefinition(
                .editDocument, title: "Edit document",
                description: """
                    Edits an open Markdown or Word document in one undo step. Read the document first. All edits refer to the \
                    same pre-edit version. Every expect must be the exact block text or fingerprint from read_document; a \
                    mismatch or overlapping edit rejects the entire call. Saves keep local version history and never overwrite \
                    an external change without the user. PDF is read-only.
                    Markdown: ops replace, insert_after, delete, replace_text, append. Text, including line endings, is inserted \
                    literally. append uses document_fingerprint or the full source as expect.
                    Word: text for replace, insert_after and append is simple Markdown (# headings, - and 1. lists, > quotes, \
                    | tables |, **bold**, *italic*, ~~strike~~, [links](https://…)); blank lines separate paragraphs. New \
                    text takes the look of the surrounding paragraphs, and replace keeps the paragraph's own style. For small \
                    changes prefer replace_text: find and text are plain, without Markdown marks or list numbers, and all other \
                    formatting stays. For tables use set_cell, insert_row and delete_row with zero-based positions. format \
                    changes the look of a whole block, or only of find.
                    """,
                input: MCPSchema.object([
                    "document": document,
                    "edits": MCPSchema.array(of: MCPSchema.object([
                        "op": MCPSchema.string("Operation. The last four are for Word.", oneOf: ["replace", "insert_after", "delete", "replace_text", "append",
                                                                                                  "set_cell", "insert_row", "delete_row", "format"]),
                        "block": MCPSchema.string("Block id from read_document. Omit for append."),
                        "expect": MCPSchema.string("Exact text or fingerprint of the target. set_cell: the cell's current text. delete_row: its cells joined with \" | \". Not needed for insert_row or a Word append."),
                        "text": MCPSchema.string("Replacement or insertion. Required except for delete, insert_row, delete_row and format."),
                        "find": MCPSchema.string("Exact text that occurs once in the block. Required for replace_text."),
                        "row": MCPSchema.integer("Word table row, from 0. insert_row adds after it; -1 adds at the top.", minimum: -1),
                        "column": MCPSchema.integer("Word table column, from 0.", minimum: 0),
                        "cells": MCPSchema.array(of: MCPSchema.string("Cell text"), "Texts for insert_row, left to right."),
                        "style": MCPSchema.string("format: body, title, heading1 to heading6, or a style name in the document."),
                        "bold": MCPSchema.boolean("format"), "italic": MCPSchema.boolean("format"), "underline": MCPSchema.boolean("format"),
                        "strike": MCPSchema.boolean("format"),
                        "color": MCPSchema.string("format: text color such as #C00000, or auto."),
                        "highlight": MCPSchema.string("format: a Word highlight color such as yellow, or none."),
                        "size": MCPSchema.number("format: font size in points."),
                        "font": MCPSchema.string("format: font name."),
                        "align": MCPSchema.string("format", oneOf: ["left", "center", "right", "justify"])
                    ], required: ["op"]),
                    "One to 100 edits. In Markdown insert_after inserts after the block's last line ending, or at EOF.", minItems: 1)
                ], required: ["edits"]), destructive: true)
        default:
            preconditionFailure("\(tool) is not a document tool")
        }
    }
}
