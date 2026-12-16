import AppKit
import SkySheetMCPKit

@MainActor
func markdownMCPChecks() async {
    Checks.currentGroup = "Markdown MCP: optimistic edits, byte fidelity, marks and undo"
    do {
        let root = try makeTemporaryDirectory()
        let url = root.appendingPathComponent("MCP.md")
        let original = "# Intro\r\n\r\nFirst **draft**.\r\n\r\n# Next\r\n\r\nLast."
        let bom = Data([0xEF, 0xBB, 0xBF])
        try (bom + Data(original.utf8)).write(to: url)

        func call(_ tool: MCPToolName, _ arguments: JSONValue = [:], error: Bool = false) async -> JSONValue {
            let response = await AIToolRouter.shared.handle(.init(tool: tool.rawValue, arguments: arguments, client: "check"))
            let text = response["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            checkEqual(response["isError"]?.boolValue, error, "\(tool.rawValue): \(text)")
            return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
        }
        _ = await call(.openFile, ["path": .string(url.path)])
        guard let document = AIDocumentTools.current as? MarkdownDocument, let editor = document.editor else {
            return fail("Markdown did not open")
        }
        defer { document.close() }
        let status = await call(.getStatus)
        checkEqual(status["documents"]?.arrayValue?.first?["editable"]?.boolValue, true)
        let first = await call(.readDocument)
        guard let blocks = first["blocks"]?.arrayValue,
              let firstID = blocks[1]["id"], let firstExpect = blocks[1]["fingerprint"],
              let nextID = blocks[2]["id"], let lastID = blocks[3]["id"],
              let docExpect = first["document_fingerprint"] else { return fail("Missing fingerprints") }
        let operation: JSONValue = ["op": "replace_text", "block": firstID, "expect": firstExpect, "find": "draft", "text": "drafted"]
        let rejected: JSONValue = ["op": "delete", "block": lastID, "expect": "stale"]
        let refused = await call(.editDocument, ["edits": [operation, rejected]], error: true)
        check(refused.stringValue?.contains("changed since you read") == true, "optimistic lock reports the stale block")
        checkEqual(document.source?.text, original)
        check(document.undoManager?.canUndo == false, "failed edit made no undo step")

        let applied = await call(.editDocument, ["edits": [operation]])
        let changed = original.replacingOccurrences(of: "draft", with: "drafted")
        checkEqual(document.source?.text, changed)
        checkEqual(editor.textView.string, changed)
        check(!((applied["changed_blocks"]?.arrayValue ?? []).isEmpty), "response contains new block ids")
        let marked = editor.textView.layoutManager?.temporaryAttribute(.backgroundColor,
                           atCharacterIndex: (changed as NSString).range(of: "drafted").location, effectiveRange: nil)
        check(marked != nil, "source edit marked in a temporary attribute")
        document.finishAutosave()
        checkEqual(try Data(contentsOf: url), bom + Data(changed.utf8))
        let next = await call(.readDocument)
        check(next["blocks"]?.arrayValue?.contains { $0["id"] == nextID && $0["text"]?.stringValue == "# Next" } == true,
              "the untouched heading kept its id")
        _ = await call(.editDocument, ["edits": [["op": "append", "expect": docExpect, "text": "!"]]], error: true)
        guard let current = next["document_fingerprint"] else { return fail("Missing document fingerprint") }
        _ = await call(.editDocument, ["edits": [["op": "append", "expect": current, "text": "\r\n\r\nTail"]]])
        checkEqual(document.source?.text, changed + "\r\n\r\nTail")
        _ = await call(.undo, ["document": .string(url.path)])
        checkEqual(document.source?.text, changed)
        _ = await call(.undo, ["document": .string(url.path), "round": true])
        checkEqual(document.source?.text, original)
        editor.textView.undo(nil)
        checkEqual(document.source?.text, changed, "round restore is one undoable user action")

        let read = await call(.readDocument)
        guard let fingerprint = read["document_fingerprint"] else { return fail("Missing document fingerprint") }
        _ = await call(.editDocument, ["edits": [["op": "append", "expect": fingerprint, "text": "\r\nTail"]]])
        editor.setMode(.source)
        editor.textView.insertText("User ", replacementRange: NSRange(location: 0, length: 0))
        _ = await call(.undo, ["document": .string(url.path)], error: true)
        let reread = await call(.readDocument)
        guard let userVersion = reread["document_fingerprint"] else { return fail("Missing document fingerprint") }
        _ = await call(.editDocument, ["edits": [["op": "append", "expect": userVersion, "text": " again"]]])
        _ = await call(.undo, ["document": .string(url.path), "round": true], error: true)
        _ = await call(.undo, ["document": .string(url.path)])
        check(document.source?.text.hasPrefix("User ") == true, "the user edit survived")
        check(document.source?.text.hasSuffix("Tail") == true, "one call undoes only the last step")

        let duplicateURL = root.appendingPathComponent("Duplicates.md")
        let duplicate = "- same\n- same\n- tail"
        try Data(duplicate.utf8).write(to: duplicateURL)
        _ = await call(.openFile, ["path": .string(duplicateURL.path)])
        guard let duplicates = AIDocumentTools.current as? MarkdownDocument, let duplicateEditor = duplicates.editor
        else { return fail("Missing duplicate-block document") }
        defer { duplicates.close() }
        let duplicateRead = await call(.readDocument)
        guard let duplicateBlocks = duplicateRead["blocks"]?.arrayValue, duplicateBlocks.count == 3,
              let deletedID = duplicateBlocks[0]["id"], let keptID = duplicateBlocks[1]["id"],
              let duplicateExpect = duplicateBlocks[0]["fingerprint"] else { return fail("Duplicate block ids") }
        let delete: JSONValue = ["op": "delete", "block": deletedID, "expect": duplicateExpect]
        _ = await call(.editDocument, ["edits": [delete]])
        _ = await call(.editDocument, ["edits": [delete]], error: true)
        checkEqual(duplicates.source?.text, "- same\n- tail")
        let afterDelete = await call(.readDocument)
        checkEqual(afterDelete["blocks"]?.arrayValue?.first?["id"], keptID)

        duplicateEditor.setMode(.source)
        duplicateEditor.textView.insertText("x", replacementRange: NSRange(location: 13, length: 0))
        let afterUser = duplicates.source?.text
        let afterUserRead = await call(.readDocument)
        guard let last = afterUserRead["blocks"]?.arrayValue?.last,
              let lastID = last["id"], let lastExpect = last["fingerprint"] else { return fail("Tail fingerprint") }
        let noOp: JSONValue = [
            ["op": "replace", "block": lastID, "expect": lastExpect, "text": "- t"],
            ["op": "insert_after", "block": lastID, "expect": lastExpect, "text": "ailx"]
        ]
        let beforeNoOp = duplicates.revision
        _ = await call(.editDocument, ["edits": noOp])
        checkEqual(duplicates.revision, beforeNoOp, "a batch with no net edit adds no undo step")
        _ = await call(.undo, ["document": .string(duplicateURL.path)], error: true)
        checkEqual(duplicates.source?.text, afterUser, "the user edit remains after a no-op AI batch")

        let tableURL = root.appendingPathComponent("BlankHeading.md")
        let table = "| | |\n|---|---|\n|a|b|\n\nKEEP\n"
        try Data(table.utf8).write(to: tableURL)
        _ = await call(.openFile, ["path": .string(tableURL.path)])
        guard let tableDoc = AIDocumentTools.current as? MarkdownDocument else { return fail("Missing table doc") }
        defer { tableDoc.close() }
        let grid = await call(.readDocument, ["table": "t1"])
        guard let gridExpect = grid["fingerprint"] else { return fail("Empty-header table should still have its source range") }
        _ = await call(.editDocument, ["edits": [["op": "delete", "block": "t1", "expect": gridExpect]]])
        checkEqual(tableDoc.source?.text, "\nKEEP\n", "deletion stops at the end of the table")

        let wordURL = root.appendingPathComponent("Word.docx")
        try FileManager.default.copyItem(at: fixtureURL("Documents/WordTable.docx"), to: wordURL)
        _ = await call(.openFile, ["path": .string(wordURL.path)])
        _ = await call(.editDocument, ["document": .string(wordURL.path), "edits": [operation]], error: true)
        if let word = AIDocumentTools.current as? WordDocument { word.close() }
    } catch {
        fail("unexpected error: \(error)")
    }
}
