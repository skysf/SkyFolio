import AppKit
import SkyDocs
import SkySheetFiles
import SkySheetMCPKit
import WebKit

@MainActor
func readerChecks() async {
    Checks.currentGroup = "reader: opening, MCP and WebKit"
    do {
        let directory = try makeTemporaryDirectory()
        let fixtures = ["Preview.md", "FieldNotes.markdown", "Signal.png"]
        for name in fixtures {
            try FileManager.default.copyItem(at: fixtureURL("Documents/" + name), to: directory.appendingPathComponent(name))
        }
        func tool(_ tool: MCPToolName, _ arguments: JSONValue = [:], error: Bool = false) async -> JSONValue {
            let result = await AIToolRouter.shared.handle(.init(tool: tool.rawValue, arguments: arguments, client: "check"))
            let text = result["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            checkEqual(result["isError"]?.boolValue, error, "\(tool) returned \(text)")
            if error { return .string(text) }
            return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .null
        }
        let url = directory.appendingPathComponent(fixtures[0])
        let notesURL = directory.appendingPathComponent(fixtures[1])
        let original = try Data(contentsOf: url)
        let opened = await tool(.openFile, ["path": .string(url.path)])
        checkEqual(opened["kind"]?.stringValue, "md")
        checkEqual(opened["editable"]?.boolValue, false)
        guard let document = AIDocumentTools.current, let preview = document.markdownPreview else {
            fail("The normal file entry did not create the Markdown window")
            return
        }
        defer { document.close() }
        let end = ContinuousClock.now + .seconds(12)
        while await preview.position() == nil, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(40)) }
        let position = await preview.position()
        check(position?.block != nil, "app script gets the block with content JavaScript disabled")
        check(!preview.view.configuration.defaultWebpagePreferences.allowsContentJavaScript, "document scripts disabled")
        let workbookRound = AISession.shared.roundID
        let workbookPhase = AISession.shared.phase
        let outline = await tool(.describeDocument)
        checkEqual(outline["outline"]?.arrayValue?.first?["title"]?.stringValue, "Harbor Ledger")
        let section = await tool(.readDocument, ["section": "Tide Log"])
        check(section["blocks"]?.arrayValue?.contains { $0["id"]?.stringValue == "t1" } == true, "section contains its table")
        let table = await tool(.readDocument, ["table": "t1"])
        checkEqual(table["rows"]?.arrayValue?[1].arrayValue?.first?.stringValue, "Beacon")
        let notes = await tool(.readDocument, ["section": "Harbor Ledger", "include": ["footnotes"]])
        checkEqual(notes["annotations"]?.arrayValue?.first?["text"]?.stringValue, "Synthetic signal notes.")
        let found = await tool(.findInDocument, ["query": "eastern pier"])
        checkEqual(found["matches"]?.arrayValue?.count, 1)
        check(document.readBlocks.contains("t1"), "the AI round marks read blocks")
        checkEqual(AISession.shared.roundID, workbookRound, "document reads keep the workbook undo round")
        checkEqual(AISession.shared.phase, workbookPhase, "document reads do not start a workbook write round")
        _ = await tool(.show, ["block": "t1"])
        let marked = try await preview.view.callAsyncJavaScript("""
            return Array.from(document.querySelectorAll(".ai-selected.ai-read")).map(e => e.dataset.block);
            """, arguments: [:], in: nil, contentWorld: .defaultClient) as? [String]
        checkEqual(marked, ["t1"], "show selects the rendered block")
        for selector in [#selector(NSDocument.save(_:)), #selector(NSDocument.saveAs(_:)), #selector(NSDocument.revertToSaved(_:))] {
            let item = NSMenuItem(title: "", action: selector, keyEquivalent: "")
            checkEqual(document.validateUserInterfaceItem(item), selector != #selector(NSDocument.revertToSaved(_:)),
                       "Markdown save item \(selector)")
        }
        _ = await tool(.writeCells, ["document": .string(url.path)], error: true)
        checkEqual(try Data(contentsOf: url), original, "open, read, search, show and refused write leave the original intact")

        let notesBytes = try Data(contentsOf: notesURL)
        let openedNotes = await tool(.openFile, ["path": .string(notesURL.path)])
        checkEqual(openedNotes["title"]?.stringValue, "Field Notes")
        if let notes = AIDocumentTools.current, let localPreview = notes.markdownPreview {
            let end = ContinuousClock.now + .seconds(12)
            while await localPreview.position() == nil, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(40)) }
            let width = try await localPreview.view.callAsyncJavaScript("""
                return document.querySelector("img")?.naturalWidth;
                """, arguments: [:], in: nil, contentWorld: .defaultClient) as? Int
            checkEqual(width, 24, "local raster image loaded through the private scheme")
            notes.close()
        }
        checkEqual(try Data(contentsOf: notesURL), notesBytes, "UTF-16 .markdown bytes unchanged")
        let link = directory.appendingPathComponent("Alias.markdown")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: notesURL)
        checkEqual(try DocumentBytes.read(link, limit: notesBytes.count), notesBytes, "regular files can be opened through a symlink")

        let folder = directory.appendingPathComponent("LinkedImages")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let signal = directory.appendingPathComponent("Signal.png")
        try FileManager.default.copyItem(at: signal, to: folder.appendingPathComponent("港口 灯.png"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Other.png"), withDestinationURL: signal)
        let assets = folder.appendingPathComponent("Images.md")
        try Data("![same folder](<港口 灯.png>) ![other folder](../Signal.png) ![link outside](Other.png)".utf8).write(to: assets)
        _ = await tool(.openFile, ["path": .string(assets.path)])
        if let current = AIDocumentTools.current, let web = current.markdownPreview {
            let end = ContinuousClock.now + .seconds(12)
            while await web.position() == nil, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(40)) }
            let widths = try await web.view.callAsyncJavaScript("""
                return Array.from(document.images).map(img => img.naturalWidth);
                """, arguments: [:], in: nil, contentWorld: .defaultClient) as? [Int]
            checkEqual(widths, [24, 0, 0], "Unicode paths load; parent-directory images and escaping symlinks require a click")
            _ = try await web.view.callAsyncJavaScript("""
                document.querySelector('a[href="skyfolio-image-link://document/i2"]').click();
                """, arguments: [:], in: nil, contentWorld: .defaultClient)
            let imageDeadline = ContinuousClock.now + .seconds(4)
            var requestedWidth: Int?
            repeat {
                requestedWidth = try await web.view.callAsyncJavaScript("""
                    return document.querySelector('[data-block="i2"] img').naturalWidth;
                    """, arguments: [:], in: nil, contentWorld: .defaultClient) as? Int
                if requestedWidth == 24 { break }
                try await Task.sleep(for: .milliseconds(40))
            } while ContinuousClock.now < imageDeadline
            checkEqual(requestedWidth, 24, "an explicit click can load the relative image")
            current.close()
        }

        let bookURL = directory.appendingPathComponent("Workbook.xlsx")
        try FileManager.default.copyItem(at: fixtureURL("IronCalc/arithmetic.xlsx"), to: bookURL)
        let bookBytes = try Data(contentsOf: bookURL)
        _ = await tool(.openFile, ["path": .string(bookURL.path)])
        check(AIWorkbooks.open.contains { $0.fileURL == bookURL }, "same entry opens a workbook")
        let status = await tool(.getStatus)
        checkEqual(status["workbooks"]?.arrayValue?.first?["kind"]?.stringValue, "xlsx")
        checkEqual(status["documents"]?.arrayValue?.first?["kind"]?.stringValue, "md")
        _ = await tool(.show, ["sheet": "Sheet1", "range": "B2"])
        checkEqual(try Data(contentsOf: bookURL), bookBytes, "opening and showing a workbook leaves it intact")
        AIWorkbooks.open.forEach { $0.close() }

        Checks.currentGroup = "reader: system Word preview and MCP"
        for name in ["WordTable", "WordFootnotes", "WordComments", "WordRevisions", "WordStrict"] {
            let fixture = fixtureURL("Documents/\(name).docx")
            let wordURL = directory.appendingPathComponent("\(name).docx")
            let original = try Data(contentsOf: fixture)
            try FileManager.default.copyItem(at: fixture, to: wordURL)
            let word = await tool(.openFile, ["path": .string(wordURL.path)])
            checkEqual(word["kind"]?.stringValue, "docx")
            checkEqual(word["editable"]?.boolValue, false)
            guard let reader = AIDocumentTools.current as? WordDocument else { fail("Word opened with the wrong document type"); break }
            checkEqual(reader.wordPreview?.previewItem?.previewItemURL?.standardizedFileURL, wordURL.standardizedFileURL,
                       "Quick Look is previewing the original file")
            let context = await tool(.describeDocument)
            checkEqual(context["user_is_on"]?.isNull, true, "Quick Look has no block position")
            switch name {
            case "WordTable":
                let table = await tool(.readDocument, ["table": "t1"])
                checkEqual(table["rows"]?.arrayValue?.last?.arrayValue?.last?.stringValue, "Bottom right")
                let found = await tool(.findInDocument, ["document": .string(wordURL.path), "query": "Bottom right"])
                checkEqual(found["matches"]?.arrayValue?.first?["block"]?.stringValue, "t1")
                let show = await tool(.show, ["block": "t1"])
                checkEqual(show["navigation_available"]?.boolValue, false)
            case "WordFootnotes", "WordComments", "WordRevisions":
                let extra: JSONValue = ["WordFootnotes": "footnotes", "WordComments": "comments", "WordRevisions": "revisions"][name]!
                let read = await tool(.readDocument, ["include": .array([extra])])
                let annotations = read["annotations"]?.arrayValue ?? []
                checkEqual(annotations.first?["kind"]?.stringValue, extra.stringValue)
                if name == "WordRevisions" {
                    let body = read["blocks"]?.arrayValue?.first?["text"]?.stringValue ?? ""
                    check(body.contains("| 2 |") && !body.contains("| 1 |"), "Word shows the accepted content of the revised cell")
                    checkEqual(annotations.last?["text"]?.stringValue, "1", "deleted Word text is available as a revision")
                }
            default: break
            }
            reader.close()
            checkEqual(try Data(contentsOf: wordURL), original, "Word file unchanged after opening, preview and MCP")
        }
        Checks.currentGroup = "reader: external reload and continuation"

        let backup = BackupStore(root: directory.appendingPathComponent("Backups"))
        try Data("# Reloaded".utf8).write(to: url)
        try await document.reload(from: url, backups: backup)
        checkEqual(document.snapshot?.model.title, "Reloaded")
        guard let saved = backup.backups(of: url).first else { fail("missing previous content backup"); return }
        checkEqual(try Data(contentsOf: saved), original, "reload backs up the exact previous bytes")
        let reloaded = await tool(.describeDocument)
        check(reloaded["notice"]?.stringValue?.contains("block ids") == true, "warns the caller that ids may have changed")

        let longURL = directory.appendingPathComponent("Long.md")
        let longBody = String(repeating: "复", count: 21_000)
        try Data(longBody.utf8).write(to: longURL)
        _ = await tool(.openFile, ["path": .string(longURL.path)])
        let first = await tool(.readDocument)
        let next = await tool(.readDocument, ["next": first["next"] ?? .null])
        let joined = (first["blocks"]?.arrayValue?.first?["text"]?.stringValue ?? "")
            + (next["blocks"]?.arrayValue?.first?["text"]?.stringValue ?? "")
        checkEqual(joined.count, longBody.count, "a long block can be read across pages without losing text")
        check(joined == longBody, "continuation preserves Unicode text")
        AIDocumentTools.current?.close()
    } catch {
        fail("unexpected error: \(error)")
    }
}
