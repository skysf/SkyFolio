import AppKit
import CryptoKit
import SkyDocs
import SkyMarkdown
import SkySheetCore
import SkySheetMCPKit
import SkyText

/// 文档和工作簿各有撤销栈；沿用同一套轮内用户编辑保护。
struct MarkdownAIRound {
    let id: UUID
    let initial: OriginalText
    let client: String
    var ledger: AIRoundLedger
    var steps = 0
    var changes = 0
    var marksBeforeSteps: [[NSRange]] = []
}

@MainActor
enum AIMarkdownTools {
    private(set) static var roundID = UUID()

    static func advanceRound() {
        roundID = UUID()
        for case let document as MarkdownDocument in AIDocumentTools.open { document.clearAIMarks() }
        for case let document as OfficeDocument in AIDocumentTools.open { document.content?.clearMarks(); document.tab?.banner = nil }
    }

    static func fingerprint(_ source: String) -> String {
        "sha256:" + SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 图片的文本范围包含外层块，按图片 id 剪整行会误删同一行的正文。
    static func editableRange(_ block: DocumentBlock, index: MarkdownLineIndex, ending: Bool = false) -> NSRange? {
        guard block.kind != .image, let lines = block.lines else { return nil }
        return index.range(of: lines, includingEnding: ending)
    }

    private static func markdown(_ arguments: AIToolArguments) throws -> MarkdownDocument {
        let resolved = try AIDocumentTools.resolve(arguments)
        guard let document = resolved as? MarkdownDocument else {
            throw AIToolError(resolved.kind == .pdf
                ? "PDFs are read-only for you: only the user can add text and images to a PDF, in SkyFolio. Choose an open Markdown document."
                : "Choose an open Word, PowerPoint or Markdown document.")
        }
        guard document.source != nil, !document.isEditingLocked else {
            throw AIToolError("This Markdown document is not ready for edits.")
        }
        guard document.editor?.textView.hasMarkedText() != true else {
            throw AIToolError("The user is composing text in this document. Wait until they finish, then read it again.")
        }
        return document
    }

    private struct Patch {
        let block: String?
        let range: NSRange
        let removed: String
        let text: String
    }

    static func edit(_ arguments: AIToolArguments) throws -> AIToolResult {
        let document = try markdown(arguments)
        guard let source = document.source else { throw AIToolError("This document is still opening.") }
        guard let edits = try arguments.array("edits"), (1...100).contains(edits.count) else {
            throw AIToolError("Pass 1 to 100 edits.")
        }
        let content = try document.currentContent()
        let lineIndex = MarkdownLineIndex(source.text)
        let patches = try edits.map { try plan($0, source: source, content: content, index: lineIndex) }
            .sorted { ($0.range.location, $0.range.length) < ($1.range.location, $1.range.length) }
        var lastStart = -1
        var lastEnd = -1
        var insertedSize = 0
        for patch in patches {
            guard patch.range.location > lastStart, patch.range.location >= lastEnd else {
                throw AIToolError("The edits overlap or insert at the same position. Send separate calls.")
            }
            lastStart = patch.range.location
            lastEnd = NSMaxRange(patch.range)
            insertedSize += patch.text.utf8.count
            guard insertedSize <= MarkdownReader.byteLimit else { throw AIToolError("The replacement text is too large.") }
        }
        let changed = patches.filter { !$0.removed.utf8.elementsEqual($0.text.utf8) }

        var next = source
        for patch in changed.reversed() { try next.replace(patch.range, with: patch.text) }
        guard source.bytes != next.bytes else {
            return .ok(["document": .string(AIDocumentTools.label(document)), "changed_blocks": [], "changes": []])
        }
        guard next.bytes.count <= MarkdownReader.byteLimit else { throw AIToolError("The edited document would exceed the size limit.") }
        // 所有 expect、编码和解析先检查完，失败不能清掉重做记录或只改半批。
        let updated = try MarkdownReader.read(next)
        let before = document.revision
        let client = AISession.shared.clientName
        var round = document.aiRound
        if round?.id != roundID || round?.client != client {
            round = MarkdownAIRound(id: roundID, initial: source, client: client,
                                    ledger: AIRoundLedger(snapshotRevision: before))
            document.clearAIMarks()
        }
        guard var round else { return .ok([:]) }
        let contiguous = round.ledger.expectedRevision == before ? round.steps : 0
        if contiguous == 0 { round.marksBeforeSteps.removeAll() }
        round.marksBeforeSteps.append(document.aiMarks)
        let ranges = changed.map { MarkdownSourceChange(old: $0.range, newLength: $0.text.utf16.count) }
        document.replaceSource(next, title: String(localized: "Edit Markdown with AI"), aiRound: round.id, ranges: ranges)
        guard document.revision != before else { throw AIToolError("The Markdown editor is unavailable.") }
        round.ledger.noteAIStep(before: before, after: document.revision)
        round.steps = contiguous + 1
        round.changes += changed.count
        document.aiRound = round

        var delta = 0
        let positions = changed.map { patch in
            let range = NSRange(location: patch.range.location + delta, length: patch.text.utf16.count)
            delta += range.length - patch.range.length
            return range
        }
        document.aiMarks.append(contentsOf: positions.filter { $0.length > 0 })
        let blocks = document.publishAIContent(updated, for: next, touched: positions)
        AIDocumentTools.makeCurrent(document)
        let response: [JSONValue] = changed.prefix(25).map { patch in
            [
                "block_before": patch.block.map(JSONValue.string) ?? .null,
                "before": .string(String(patch.removed.unicodeScalars.prefix(160))),
                "after": .string(String(patch.text.unicodeScalars.prefix(160)))
            ]
        }
        var result: [String: JSONValue] = [
            "document": .string(AIDocumentTools.label(document)),
            "changed_blocks": .array(blocks.sorted().map(JSONValue.string)), "changes": .array(response),
            "change_count": .number(Double(changed.count)), "changes_truncated": .bool(changed.count > response.count),
            "save": document.fileURL == nil ? "unsaved" : "queued"
        ]
        AIDocumentTools.addReloadNotice(document, to: &result)
        return .ok(.object(result), changed: true)
    }

    private static func plan(_ raw: JSONValue, source: OriginalText, content: MarkdownDocumentContent,
                             index: MarkdownLineIndex) throws -> Patch {
        let arguments = AIToolArguments(raw)
        let operation = try arguments.requiredString("op")
        guard let expect = raw["expect"]?.stringValue else { throw AIToolError("Every edit needs expect from read_document.") }
        func textForEdit() throws -> String {
            guard let text = raw["text"]?.stringValue else { throw AIToolError("text must be a string.") }
            return text
        }
        func check(_ actual: String, for name: String) throws {
            guard expect.utf8.elementsEqual(actual.utf8) || expect == fingerprint(actual) else {
                throw AIToolError("\(name) changed since you read it. Call read_document again; nothing was edited.")
            }
        }
        if operation == "append" {
            guard !arguments.has("block") else { throw AIToolError("Omit block for append.") }
            try check(source.text, for: "The document")
            return Patch(block: nil, range: NSRange(location: index.length, length: 0), removed: "", text: try textForEdit())
        }

        let id = try arguments.requiredString("block")
        guard let position = content.model.index(of: id) else {
            throw AIToolError("No block \(id). Call read_document again.")
        }
        let block = content.model.blocks[position]
        guard let bodyRange = editableRange(block, index: index),
              let wholeLine = editableRange(block, index: index, ending: true) else {
            throw AIToolError("Block \(id) has no independent source range. Choose its surrounding Markdown block.")
        }
        let body = try source.substring(in: bodyRange)
        try check(body, for: block.id)
        switch operation {
        case "replace":
            return Patch(block: block.id, range: bodyRange, removed: body, text: try textForEdit())
        case "insert_after":
            return Patch(block: block.id, range: NSRange(location: NSMaxRange(wholeLine), length: 0), removed: "", text: try textForEdit())
        case "delete":
            return Patch(block: block.id, range: wholeLine, removed: try source.substring(in: wholeLine), text: "")
        case "replace_text":
            guard let find = raw["find"]?.stringValue, !find.isEmpty else { throw AIToolError("replace_text needs a nonempty find string.") }
            let blockText = body as NSString
            let first = blockText.range(of: find, options: .literal)
            guard first.location != NSNotFound else { throw AIToolError("find is absent from \(id). Read the block again.") }
            let more = NSRange(location: first.location + 1, length: blockText.length - first.location - 1)
            guard blockText.range(of: find, options: .literal, range: more).location == NSNotFound else {
                throw AIToolError("find occurs more than once in \(id). Include more surrounding text.")
            }
            let range = NSRange(location: bodyRange.location + first.location, length: first.length)
            return Patch(block: block.id, range: range, removed: find, text: try textForEdit())
        default:
            throw AIToolError("Unknown Markdown edit op: \(operation).")
        }
    }

    static func undo(_ arguments: AIToolArguments) throws -> AIToolResult {
        let document = try markdown(arguments)
        let client = AISession.shared.clientName
        if try arguments.bool("round") == true {
            try undoRound(document, client: client)
            return .ok(["document": .string(AIDocumentTools.label(document)), "undone": "round"])
        }
        guard var round = document.aiRound, round.client == client, round.steps > 0,
              round.ledger.expectedRevision == document.revision, let manager = document.undoManager,
              manager.canUndo else {
            throw AIToolError("There is no consecutive AI edit of yours to undo. Changes made by the user are protected.")
        }
        let before = document.revision
        manager.undo()
        guard document.revision != before else { throw AIToolError("There is no edit of yours left to undo.") }
        round.steps -= 1
        round.ledger.noteAIStep(before: before, after: document.revision)
        document.aiMarks = round.marksBeforeSteps.popLast() ?? []
        document.aiRound = round
        document.editor?.markAI(document.aiMarks)
        return .ok(["document": .string(AIDocumentTools.label(document)), "undone": "last change"])
    }

    static func undoRound(_ document: MarkdownDocument, client: String? = nil) throws {
        guard !document.isEditingLocked, document.editor?.textView.hasMarkedText() != true,
              let round = document.aiRound, client == nil || client == round.client else {
            throw AIToolError("There is no AI round to undo now.")
        }
        guard round.ledger.onlyAIChanged(currentRevision: document.revision) else {
            throw AIToolError("The user edited this document during or after the round. Undoing the round would remove their changes.")
        }
        document.replaceSource(round.initial, title: String(localized: "Undo AI Changes"), aiRound: round.id)
        document.aiRound = nil
        document.clearAIMarks()
    }
}
