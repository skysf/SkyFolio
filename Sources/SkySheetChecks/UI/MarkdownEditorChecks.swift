import AppKit
import SkyDocs
import SkySheetFiles
import SkyText

@MainActor
func markdownEditorChecks() async {
    Checks.currentGroup = "Markdown editor: native editing, highlight, history and recovery"
    do {
        let root = try makeTemporaryDirectory()
        let url = root.appendingPathComponent("Editor.md")
        let copy = root.appendingPathComponent("SavedCopy.md")
        let original = "# Title\r\n\r\n**Body**"
        let bom = Data([0xEF, 0xBB, 0xBF])
        try (bom + Data(original.utf8)).write(to: url)
        let controller = NSDocumentController.shared
        guard let document = try controller.makeDocument(withContentsOf: url, ofType: DocumentKind.markdown.contentTypes[0]) as? MarkdownDocument
        else { return fail("Markdown document controller") }
        controller.addDocument(document)
        document.makeWindowControllers()
        defer { document.close() }
        guard let editor = document.editor else { return fail("Markdown editor not hosted") }
        checkEqual(editor.mode, .preview)
        editor.setMode(.source)
        let view = editor.textView
        check(view.layoutManager != nil && !view.isRichText && view.usesFindBar, "native plain source and find bar")
        check(!view.isAutomaticQuoteSubstitutionEnabled && !view.isAutomaticDashSubstitutionEnabled
              && !view.isAutomaticTextReplacementEnabled && !view.smartInsertDeleteEnabled, "smart substitutions disabled")
        let color = view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil)
        check(color != nil, "heading is colored by the layout manager")
        // 打开时写进去的原文要带等宽字和跟随外观的颜色，深色外观下才看得见（MarkdownTextView.sourceAttributes）。
        let loaded = view.textStorage!.attributes(at: view.string.utf16.count - 1, effectiveRange: nil)
        check((loaded[.font] as? NSFont)?.isFixedPitch == true, "loaded source uses the monospaced font")
        checkEqual(loaded[.foregroundColor] as? NSColor, NSColor.textColor, "loaded source follows the appearance's text color")
        checkEqual(try Data(contentsOf: url), bom + Data(original.utf8))
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        view.insertNewline(nil)
        check(editor.editError == nil, editor.editError ?? "native Return applied")
        view.insertText("\"--中文", replacementRange: view.selectedRange())
        document.finishAutosave()
        let edited = original + "\r\n\"--中文"
        checkEqual(view.string, edited)
        checkEqual(try Data(contentsOf: url), bom + Data(edited.utf8))
        check(!document.isDocumentEdited, "autosave clears the pending state")
        view.undo(nil)
        document.finishAutosave()
        checkEqual(try Data(contentsOf: url), bom + Data((original + "\r\n").utf8))
        view.redo(nil)
        document.finishAutosave()
        checkEqual(try Data(contentsOf: url), bom + Data(edited.utf8))
        editor.setMode(.split)
        checkEqual(editor.mode, .split)
        editor.setMode(.preview)
        checkEqual(view.string, edited)

        let disk = Data("# External\n".utf8)
        try disk.write(to: url)
        editor.setMode(.source)
        view.insertText("X", replacementRange: NSRange(location: 2, length: 0))
        document.finishAutosave()
        check(document.isDocumentEdited, "conflict retains the user's edit")
        checkEqual(try Data(contentsOf: url), disk)
        let store = RecoveryStore(root: root.appendingPathComponent("Recovery"))
        let recovery = RecoveryCoordinator(store: store)
        recovery.writeCopies()
        recovery.drain()
        guard let entry = store.entries().first, let format = entry.textFormat else { return fail("Markdown recovery copy") }
        let recovered = try OriginalText(Data(contentsOf: store.dataURL(entry)), format: format)
        checkEqual(recovered.text, view.string)
        let restored = MarkdownDocument()
        try restored.adoptRecovery(recovered, entry: entry)
        check(restored.fileURL == nil && restored.isDocumentEdited, "recover in an untitled document")
        checkEqual(restored.snapshot?.source?.bytes, recovered.bytes)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            document.save(to: copy, ofType: DocumentKind.markdown.contentTypes[0], for: .saveAsOperation) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        checkEqual(try Data(contentsOf: copy), recovered.bytes)
        checkEqual(try Data(contentsOf: url), disk)
        try Data("# New disk version".utf8).write(to: copy)
        try document.reloadDiscardingEdits()
        checkEqual(view.string, "# New disk version")
        check(!document.isDocumentEdited, "reload resets the pending state")
    } catch {
        fail("unexpected error: \(error)")
    }
}
