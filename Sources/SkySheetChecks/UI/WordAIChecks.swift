import AppKit
import SkyDocs
import SkySheetMCPKit
import SkyWord

/// AI 经 MCP 读、改 Word：先读后改、按编号找、撤销，和用户中间插手时不许撤。
@MainActor
func wordAIChecks() async {
    Checks.currentGroup = "word and AI"
    do {
        let root = try makeTemporaryDirectory()
        let url = root.appendingPathComponent("Plan.docx")
        let original = try BlankWordDocument.data(markdown: "# Plan\n\nPay within **30** days.\n\n1. First\n2. Second\n\n| Item | Cost |\n|---|---|\n| Desk | 100 |\n| Lamp | 20 |\n\nEnd.")
        try original.write(to: url)

        func call(_ tool: MCPToolName, _ arguments: JSONValue = [:], error: Bool = false, line: UInt = #line) async -> JSONValue {
            let response = await AIToolRouter.shared.handle(.init(tool: tool.rawValue, arguments: arguments, client: "check"))
            let text = response["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            checkEqual(response["isError"]?.boolValue, error, "\(tool.rawValue): \(text)", line: line)
            return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
        }
        func edit(_ edits: [JSONValue], error: Bool = false, line: UInt = #line) async -> JSONValue {
            await call(.editDocument, ["document": "Plan.docx", "edits": .array(edits)], error: error, line: line)
        }
        let opened = await call(.openFile, ["path": .string(url.path)])
        checkEqual(opened["editable"]?.boolValue, true)
        guard let document = AIDocumentTools.current as? WordDocument, let session = document.session else { return fail("Word did not open") }
        defer { document.close() }
        func texts() -> [String] { session.file.bodyParagraphs.map { session.file.text(of: $0) ?? "" } }
        func fingerprint(_ block: String) async -> JSONValue {
            let answer = await call(.readDocument, block.hasPrefix("t") ? ["document": "Plan.docx", "table": .string(block)] : ["document": "Plan.docx", "from": .string(block), "to": .string(block)])
            return answer["fingerprint"] ?? answer["blocks"]?.arrayValue?.first?["fingerprint"] ?? .null
        }
        let read = await call(.readDocument, ["document": "Plan.docx"])
        checkEqual(read["blocks"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.prefix(4), ["# Plan", "Pay within **30** days.", "1. First", "2. Second"])
        checkEqual(document.readBlocks.contains("b2"), true, "what AI read is marked")

        // 有一条对不上，整批不做。
        let refused = await edit([["op": "replace_text", "block": "b2", "expect": "Pay within **30** days.", "find": "30", "text": "45"], ["op": "delete", "block": "b3", "expect": "stale"]], error: true)
        check(refused.stringValue?.contains("changed since you read") == true, "says what is stale")
        checkEqual(session.revision, 0, "nothing was edited")
        checkEqual(document.isDocumentEdited, false)

        let applied = await edit([
            ["op": "replace_text", "block": "b2", "expect": await fingerprint("b2"), "find": "30", "text": "45"],
            ["op": "replace", "block": "b3", "expect": "1. First", "text": "1. **Very** first"],
            ["op": "insert_after", "block": "b4", "expect": "2. Second", "text": "2. Third\n\n## Notes\n\nSee [site](https://example.com)."],
            ["op": "set_cell", "block": "t1", "row": 1, "column": 1, "expect": "100", "text": "120"],
            ["op": "append", "text": "Signed."],
        ])
        checkEqual(texts(), ["Plan", "Pay within 45 days.", "Very first", "Second", "Third", "Notes", "See site.", "Item", "Cost", "Desk", "120", "Lamp", "20", "End.", "Signed."])
        let now = await call(.readDocument, ["document": "Plan.docx"])
        let shown = now["blocks"]?.arrayValue?.compactMap { $0["text"]?.stringValue } ?? []
        checkEqual(Array(shown.prefix(7)), ["# Plan", "Pay within **45** days.", "1. **Very** first", "2. Second", "3. Third", "## Notes", "See [site](<https://example.com>)."], "small edits keep the format, new ones follow the list")
        checkEqual(now["blocks"]?.arrayValue?.compactMap { $0["id"]?.stringValue }.prefix(4), ["b1", "b2", "b3", "b4"], "blocks keep their ids")
        check(applied["changed_blocks"]?.arrayValue?.contains("b2") == true && applied["changed_blocks"]?.arrayValue?.contains("t1") == true, "says what changed: \(applied["changed_blocks"] ?? .null)")
        checkEqual(document.tab?.mode, .edit, "the change is on view")
        checkEqual(document.tab?.banner, "check edited 5 places")
        check(document.aiMarks.count >= 5, "and marked")
        document.saving?.flush()
        checkEqual(try DocxReader.read(Data(contentsOf: url)).blocks[1].text, "Pay within 45 days.", "saved")

        // 表格的行，整块的样子。
        _ = await edit([["op": "insert_row", "block": "t1", "row": 2, "cells": ["Chair", "80"]]])
        checkEqual(try session.model().blocks.first { $0.id == "t1" }?.table?.rows, [["Item", "Cost"], ["Desk", "120"], ["Lamp", "20"], ["Chair", "80"]])
        _ = await edit([["op": "delete_row", "block": "t1", "row": 1, "expect": "Desk | 120"]])
        _ = await edit([["op": "format", "block": "b1", "expect": "# Plan", "align": "center", "color": "#C00000", "size": 20],
                        ["op": "format", "block": "b2", "expect": await fingerprint("b2"), "find": "45", "bold": false, "highlight": "yellow"]])
        checkEqual(try session.model().blocks[1].markdown, "Pay within 45 days.")
        let page = session.page.html()
        check(page.contains("text-align:center") && page.contains("#C00000") && page.contains("background:#ffff00"), "the look changed")
        let ids = session.file.bodyParagraphs
        checkEqual(ids.count, texts().count)

        for (bad, reason) in [
            (["op": "replace_text", "block": "b2", "expect": await fingerprint("b2"), "find": "absent", "text": "x"], "absent"),
            (["op": "replace_text", "block": "t1", "expect": await fingerprint("t1"), "find": "2", "text": "x"], ""),
            (["op": "set_cell", "block": "t1", "row": 9, "column": 0, "expect": "", "text": "x"], "outside"),
            (["op": "replace", "block": "t1", "expect": await fingerprint("t1"), "text": "x"], "is a table"),
            (["op": "format", "block": "b2", "expect": await fingerprint("b2")], "format needs"),
            (["op": "nonsense", "block": "b2", "expect": ""], "Unknown edit op"),
        ] as [(JSONValue, String)] where reason != "" {
            let answer = await edit([bad], error: true)
            check(answer.stringValue?.contains(reason) == true, "\(reason): \(answer)")
        }

        // 撤一步、撤一轮。
        let beforeUndo = texts()
        _ = await call(.undo, ["document": "Plan.docx"])
        checkEqual(texts(), beforeUndo)
        check(!session.page.html().contains("#C00000"), "the last call is undone as one step")
        _ = await call(.undo, ["document": "Plan.docx", "round": true])
        checkEqual(texts(), ["Plan", "Pay within 30 days.", "First", "Second", "Item", "Cost", "Desk", "100", "Lamp", "20", "End."], "the whole round")
        checkEqual(document.aiMarks, [], "no marks left")
        document.saving?.flush()
        checkEqual(try Data(contentsOf: url), original, "back to the original bytes")

        // 用户插进来改过：整轮不许撤，免得把用户的也撤了。
        _ = await edit([["op": "append", "text": "AI line"]])
        session.select(WordSelection(at: WordPoint(paragraph: session.file.bodyParagraphs[0], offset: 0)))
        session.edit("Typing") { WordSelection(at: try $0.replaceText(in: $1, with: "My ")) }
        checkEqual(document.tab?.canUndoRound, false, "the banner's button goes grey")
        let protected = await call(.undo, ["document": "Plan.docx", "round": true], error: true)
        check(protected.stringValue?.contains("user edited") == true, "protected")
        checkEqual(texts().first, "My Plan")

        // 找、指、位置。
        let found = await call(.findInDocument, ["document": "Plan.docx", "query": "lamp"])
        checkEqual(found["matches"]?.arrayValue?.first?["block"]?.stringValue, "t1")
        let pointed = await call(.show, ["document": "Plan.docx", "block": "t1"])
        checkEqual(pointed["navigation_available"]?.boolValue, true)
        checkEqual(session.shownBlock(named: "t1"), session.names.element(named: "t1"))

        // 新建一份带内容的。
        let project = root.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let made = try BlankWordDocument.data(markdown: "# New\n\n- a")
        checkEqual(try DocxReader.read(made).blocks.map(\.text), ["New", "• a"])

        // 限制编辑的不改，说清楚为什么。
        let lockedURL = root.appendingPathComponent("Locked.docx")
        try protectedSample(original).write(to: lockedURL)
        let locked = await call(.openFile, ["path": .string(lockedURL.path)])
        checkEqual(locked["editable"]?.boolValue, false)
        let no = await call(.editDocument, ["document": "Locked.docx", "edits": [["op": "append", "text": "x"]]], error: true)
        check(no.stringValue?.contains("restricted") == true, "\(no)")
        (AIDocumentTools.current as? WordDocument)?.close()
        for case let other as WordDocument in AIDocumentTools.open where other.fileURL == lockedURL { other.close() }
    } catch { fail("unexpected \(error)") }
}
