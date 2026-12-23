import AppKit
import PDFKit
import SkyDocs
import SkyPDF
import SkyPDFEditor
import SkySheetFiles
import SkySheetMCPKit

/// Mac 上的 PDF 文档：打开、草稿、改名、外面改文件、导出、菜单和 MCP。原 PDF 一个字节都不许变。
@MainActor
func pdfDocumentChecks() async {
    let previousOverride = SafetyFolders.applicationSupportOverride
    let previousConfirm = SkyPDFDocument.confirmDiscard
    defer {
        SafetyFolders.applicationSupportOverride = previousOverride
        SkyPDFDocument.confirmDiscard = previousConfirm
        AIDocumentTools.open.forEach { $0.close() }
    }
    do {
        let root = try makeTemporaryDirectory()
        SafetyFolders.applicationSupportOverride = root.appendingPathComponent("Application Support", isDirectory: true)
        let folder = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await pdfOpeningChecks(folder)
        try await pdfDraftChecks(folder)
        try await pdfReloadChecks(folder)
        try await pdfExportUIChecks(folder)
        try await pdfMenuChecks(folder)
        try await pdfMCPChecks(folder)
        try await pdfDeletionChecks(root)
    } catch { fail("unexpected error: \(error)") }
}

@MainActor
private func openPDF(_ url: URL) async throws -> SkyPDFDocument {
    let (document, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
    guard let pdf = document as? SkyPDFDocument else { throw CocoaError(.fileReadUnknown) }
    return pdf
}

@MainActor
private func pdfOpeningChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: one document per file"
    let url = folder.appendingPathComponent("Harbor.pdf")
    let original = try PDFSamples.plain(pages: 3)
    try original.write(to: url)
    // 几乎同时打开两次：读文件在后台，第二次来的时候第一份还没建好。
    async let first = openPDF(url)
    async let second = openPDF(url)
    let pair = try await (first, second)
    check(pair.0 === pair.1, "opening a PDF twice at once gives one document")
    let again = try await openPDF(url)
    check(again === pair.0, "opening it again gives the same document")
    let link = folder.appendingPathComponent("Alias.pdf")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
    let linked = try await openPDF(link)
    check(linked === pair.0, "opening it through a symbolic link gives the same document")
    let upper = folder.appendingPathComponent("HARBOR.pdf")
    if FileManager.default.fileExists(atPath: upper.path) {
        let cased = try await openPDF(upper)
        check(cased === pair.0, "a different letter case gives the same document")
    }
    checkEqual(NSDocumentController.shared.documents.count { $0 is SkyPDFDocument }, 1)
    checkEqual(pair.0.session?.pageSizes.count, 3)
    checkEqual(pair.0.kind, .pdf)
    NSDocumentController.shared.documents.filter { $0 is SkyPDFDocument }.forEach { $0.close() }

    for (name, bytes) in [("Broken.pdf", Data("not a pdf".utf8)), ("Locked.pdf", try PDFSamples.locked())] {
        let bad = folder.appendingPathComponent(name)
        try bytes.write(to: bad)
        do {
            _ = try await openPDF(bad)
            fail("\(name) must not open")
        } catch {
            let expected: PDFSourceError = name == "Broken.pdf" ? .unreadable : .passwordProtected
            check(error.localizedDescription.contains(expected.localizedDescription), "\(name) explains why: \(error.localizedDescription)")
        }
    }
    checkEqual(try Data(contentsOf: url), original)
}

@MainActor
private func pdfDraftChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: drafts survive closing, moving and failing"
    let url = folder.appendingPathComponent("Draft.pdf")
    let original = try PDFSamples.plain(pages: 2)
    try original.write(to: url)
    var document = try await openPDF(url)
    guard var session = document.session else { return fail("no session") }
    session.addText()
    session.setEditingText("Berth 4 confirmed")
    try session.addImage(try PDFSamples.image(width: 200, height: 100))
    session.page = 1
    session.addText()
    session.setEditingText("typed right before closing")
    check(!document.isDocumentEdited, "additions do not mark the PDF as unsaved")
    let closed = await PDFCloseProbe.canClose(document)
    check(closed, "closing does not ask anything")
    let saved = session.markups
    checkEqual(saved.count, 3)
    document.close()

    document = try await openPDF(url)
    session = document.session!
    checkEqual(session.markups, saved, "reopening restores every addition, including the last typed text")
    check(document.tab?.sourceChanged == false && !session.canUndo, "an unchanged PDF opens without a warning")

    // 改名：草稿跟着走，之后的改动也写在新名字下。
    let renamed = folder.appendingPathComponent("Renamed.pdf")
    try FileManager.default.moveItem(at: url, to: renamed)
    document.presentedItemDidMove(to: renamed)
    try await Task.sleep(for: .milliseconds(200))
    checkEqual(document.fileURL?.lastPathComponent, "Renamed.pdf")
    session.selection = session.markups[0].id
    session.deleteSelection()
    let remaining = session.markups
    check(document.finishDraft(), "the draft is written under the new name")
    document.close()
    checkEqual(try SkyPDFDocument.draftStore.load(for: url, source: original)?.markups.count ?? 0, 0, "nothing stays under the old name")
    document = try await openPDF(renamed)
    session = document.session!
    checkEqual(session.markups, remaining, "the renamed PDF keeps its additions")

    // 草稿存不下去：看得见，关闭时要问。
    let drafts = SkyPDFDocument.draftStore.root
    try FileManager.default.removeItem(at: drafts)
    try Data("in the way".utf8).write(to: drafts)
    session.move(remaining[0].id, by: CGSize(width: 5, height: 5))
    check(!document.finishDraft(), "a failed draft is reported")
    check(document.isDocumentEdited && document.tab?.draftError != nil, "and shown to the user")
    check(NSDocumentController.shared.hasEditedDocuments, "quitting will ask as well")
    var asked = 0
    SkyPDFDocument.confirmDiscard = { _, _, answer in asked += 1; answer(false) }
    let refused = await PDFCloseProbe.canClose(document)
    check(!refused && asked == 1, "closing asks first when additions are not saved")
    try FileManager.default.removeItem(at: drafts)
    document.retryDraft()
    check(document.finishDraft() && !document.isDocumentEdited && document.tab?.draftError == nil, "trying again clears the problem")
    document.close()

    // 草稿坏了：说出来，不当成没有；旧的那份留着。
    let files = (FileManager.default.enumerator(at: drafts, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
    guard let manifest = files.first(where: { $0.lastPathComponent == "draft.json" }) else { return fail("no draft on disk: \(files)") }
    try Data("{".utf8).write(to: manifest)
    document = try await openPDF(renamed)
    check(document.tab?.problem != nil && document.session?.markups.isEmpty == true, "an unreadable draft is explained")
    document.session?.addText()
    check(document.finishDraft(), "new additions are still saved")
    document.close()
    document = try await openPDF(renamed)
    checkEqual(document.session?.markups.count, 1)
    document.close()
    checkEqual(try Data(contentsOf: renamed), original, "the PDF itself never changed")
}

@MainActor
private func pdfReloadChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: another app changes the file"
    let url = folder.appendingPathComponent("Changing.pdf")
    try PDFSamples.plain(pages: 4).write(to: url)
    var document = try await openPDF(url)
    document.session?.page = 3
    document.session?.addText()
    document.session?.finishEditing()
    let shorter = try PDFSamples.plain(pages: 2, size: CGSize(width: 400, height: 500))
    try shorter.write(to: url)
    let backups = BackupStore(root: folder.appendingPathComponent("Backups"))
    document.session?.beginEditing(document.session?.markups.first?.id)
    try await document.reload(from: url, backups: backups)
    checkEqual(document.session?.pageSizes.count, 4, "the page is not swapped while the user is typing")
    document.session?.finishEditing()
    try await document.reload(from: url, backups: backups)
    checkEqual(document.session?.pageSizes.count, 2, "the new version is shown")
    checkEqual(document.session?.markups.first?.page, 1, "additions are kept on a page that exists")
    check(document.tab?.sourceChanged == true, "the user is asked to check positions")
    check(document.session?.canUndo == false, "undo does not reach into the old version")
    checkEqual(backups.backups(of: url).count, 0, "no copies of the old PDF pile up")
    document.close()
    document = try await openPDF(url)
    check(document.tab?.sourceChanged == true, "the reminder is still there after reopening")
    document.acceptChangedSource()
    check(document.finishDraft(), "the confirmation is saved")
    document.close()
    document = try await openPDF(url)
    check(document.tab?.sourceChanged == false, "and goes away once the user confirmed")
    document.close()
    checkEqual(try Data(contentsOf: url), shorter)
}

@MainActor
private func pdfExportUIChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: exporting never touches the original"
    let url = folder.appendingPathComponent("Export me.pdf")
    let original = try PDFSamples.plain(pages: 3)
    try original.write(to: url)
    let document = try await openPDF(url)
    defer { document.close() }
    guard let session = document.session else { return fail("no session") }
    session.addText()
    session.setEditingText("Signed at the pier")
    checkEqual(SkyPDFDocument.exportName(for: url), "Export me (Annotated).pdf")
    let target = folder.appendingPathComponent(SkyPDFDocument.exportName(for: url))
    var exported = await document.export(pages: nil, to: target)
    check(exported, "export succeeds: \(String(describing: document.tab?.exportResult))")
    checkEqual(PDFDocument(url: target)?.pageCount, 3)
    check(PDFDocument(url: target)?.page(at: 0)?.string?.contains("Signed at the pier") == true, "text still being typed is exported too")
    exported = await document.export(pages: [0, 2], to: target)
    checkEqual(PDFDocument(url: target)?.pageCount, 2, "an earlier export can be replaced")

    let link = folder.appendingPathComponent("Sneaky.pdf"), hard = folder.appendingPathComponent("Hard.pdf")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
    try FileManager.default.linkItem(at: url, to: hard)
    for blocked in [url, link, hard, folder.appendingPathComponent("EXPORT ME.pdf")] {
        exported = await document.export(pages: nil, to: blocked)
        check(!exported, "\(blocked.lastPathComponent) is the original and must be refused")
        if case .failure(let failure) = document.tab?.exportResult {
            checkEqual(failure.reason, PDFExportError.wouldReplaceSource.localizedDescription)
        }
        checkEqual(try Data(contentsOf: url), original, "after trying \(blocked.lastPathComponent)")
    }
    exported = await document.export(pages: nil, to: folder.appendingPathComponent("Missing folder/Out.pdf"))
    check(!exported, "a failed write is reported")
    if case .failure(let failure) = document.tab?.exportResult { check(!failure.reason.isEmpty, "with a reason") }
    else { fail("the failure is shown to the user") }
    try FileManager.default.removeItem(at: hard)
}

@MainActor
private func pdfMenuChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: menu commands and keyboard"
    let url = folder.appendingPathComponent("Menu.pdf")
    let original = try PDFSamples.plain(pages: 2)
    try original.write(to: url)
    let document = try await openPDF(url)
    defer { document.close() }
    guard let session = document.session, let window = document.windowControllers.first?.window,
          let controller = window.contentViewController as? PDFViewController else { return fail("no window") }
    for selector in [#selector(NSDocument.save(_:)), #selector(NSDocument.saveAs(_:)), #selector(NSDocument.revertToSaved(_:))] {
        check(!document.validateUserInterfaceItem(NSMenuItem(title: "", action: selector, keyEquivalent: "")), "\(selector) is unavailable for a PDF")
    }
    check(document.writableTypes(for: .saveOperation).isEmpty, "a PDF can never be saved in place")
    let menu = MainMenu.build()
    let file = menu.items.compactMap(\.submenu).first { $0.title == "File" }
    checkEqual(file?.items.first { $0.action == #selector(SkyPDFDocument.exportPDF(_:)) }?.keyEquivalent, "e")

    let stage = PDFStage(session, window: window)
    await stage.settle()
    stage.window.makeFirstResponder(controller.view)
    session.addText()
    await stage.settle()
    check(stage.window.firstResponder is NSTextView, "adding text puts the keyboard into the text field")
    let undo = NSMenuItem(title: "Undo", action: #selector(PDFViewController.undo(_:)), keyEquivalent: "z")
    stage.type("Pier")
    await stage.settle()
    check(controller.validateMenuItem(undo), "typing can be undone")
    controller.undo(nil)
    checkEqual(session.editing?.string, "Text", "⌘Z while typing takes back the letters, not the box")
    controller.redo(nil)
    checkEqual(session.editing?.string, "Pier")
    stage.press(.delete)
    checkEqual(session.editing?.string, "Pie")
    stage.press(.escape)
    await stage.settle()
    check(stage.window.firstResponder === controller.view, "the keyboard goes back to the page: \(String(describing: stage.window.firstResponder))")
    check(controller.validateMenuItem(undo) && undo.title != "Undo", "Undo names the action: \(undo.title)")
    controller.undo(nil)
    controller.undo(nil)
    check(session.markups.isEmpty && !controller.validateMenuItem(undo), "⌘Z takes back the typing, then the box")
    controller.redo(nil)
    checkEqual(session.markups.count, 1)
    session.selection = session.markups[0].id
    let delete = NSMenuItem(title: "Delete", action: #selector(PDFViewController.delete(_:)), keyEquivalent: "")
    check(controller.validateMenuItem(delete), "Edit > Delete is available for the selection")
    stage.press(.delete)
    check(session.markups.isEmpty, "the delete key removes the selected markup")
    check(!controller.validateMenuItem(delete), "nothing left to delete")
    checkEqual(try Data(contentsOf: url), original)
}

@MainActor
private func pdfMCPChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: MCP reads, finds and turns pages"
    let url = folder.appendingPathComponent("Reader.pdf")
    let original = try PDFSamples.plain(pages: 5)
    try original.write(to: url)
    let opened = await pdfTool(.openFile, ["path": .string(url.path)])
    checkEqual(opened["kind"]?.stringValue, "pdf")
    checkEqual(opened["editable"]?.boolValue, false)
    checkEqual(opened["pages"]?.doubleValue, 5)
    checkEqual(opened["title"]?.stringValue, "Reader.pdf", "the title is the file, not the first page heading")
    guard let document = AIDocumentTools.current as? SkyPDFDocument else { return fail("open_file did not open a PDF document") }
    defer { document.close() }
    let outline = await pdfTool(.describeDocument)
    checkEqual(outline["outline"]?.arrayValue?.count, 5, "one heading per page")
    checkEqual(outline["text_ready"]?.boolValue, true)
    let section = await pdfTool(.readDocument, ["section": "Page 4"])
    check(section["blocks"]?.arrayValue?.contains { $0["text"]?.stringValue?.contains("Harbor page 4, line 1") == true } == true, "reads one page")
    let found = await pdfTool(.findInDocument, ["document": "Reader.pdf", "query": "page 5, line 12"])
    guard let block = found["matches"]?.arrayValue?.first?["block"]?.stringValue else { return fail("find found nothing: \(found)") }
    let shown = await pdfTool(.show, ["document": "Reader.pdf", "block": .string(block)])
    checkEqual(shown["page"]?.doubleValue, 5)
    checkEqual(document.session?.page, 4, "show turns to the page of the match")
    let status = await pdfTool(.getStatus)
    let mine = status["documents"]?.arrayValue?.first { $0["document"]?.stringValue == "Reader.pdf" }
    checkEqual(mine?["user_is_on_page"]?.doubleValue, 5)
    document.session?.addText()
    let busy = await pdfTool(.show, ["document": "Reader.pdf", "block": "b1"])
    checkEqual(busy["navigation_available"]?.boolValue, false, "the page is not turned while the user types")
    checkEqual(document.session?.page, 4)
    document.session?.finishEditing()
    for (tool, arguments) in [(MCPToolName.editDocument, ["document": "Reader.pdf", "edits": [["op": "delete", "block": "b1", "expect": "x"]]] as JSONValue),
                              (.undo, ["document": "Reader.pdf"])] {
        let refused = await pdfTool(tool, arguments, error: true)
        check(refused.stringValue?.contains("PDF") == true, "\(tool.rawValue) explains that PDFs are read-only: \(refused)")
    }
    checkEqual(document.session?.markups.count, 1, "the AI cannot take back the user's additions")

    // 读文字要好几秒的文件：打开、问状态都不等它。
    let long = folder.appendingPathComponent("Long.pdf")
    try PDFSamples.plain(pages: 500).write(to: long)
    let clock = ContinuousClock.now
    let first = await pdfTool(.openFile, ["path": .string(long.path)])
    let openTime = clock.duration(to: .now)
    let ready = first["text_ready"]?.boolValue
    let last = await pdfTool(.readDocument, ["document": "Long.pdf", "section": "Page 500"])
    check(last["blocks"]?.arrayValue?.count ?? 0 > 1, "the read waits until the text is there")
    print("pdf MCP: 500 pages open in \(openTime) (text_ready \(ready ?? false)), first read done after \(clock.duration(to: .now))")
    AIDocumentTools.current?.close()
    checkEqual(try Data(contentsOf: url), original)
}

@MainActor
private func pdfDeletionChecks(_ root: URL) async throws {
    Checks.currentGroup = "pdf: L3 delete keeps its protections"
    let store = WorkspaceStore(catalogURL: root.appendingPathComponent("workspace.json"), localRootURL: root.appendingPathComponent("Local", isDirectory: true),
                               iCloudRootURL: .some(nil))
    WorkspaceController.shared.replaceStoreForTesting(store)
    let project = try store.createProjectFolder(name: "Harbor", storage: .local)
    try store.setMCPAccessLevel(.l3)
    let url = project.url.appendingPathComponent("Trash me.pdf")
    try PDFSamples.plain(pages: 1).write(to: url)
    let document = try await openPDF(url)
    let previous = AIWorkspaceTools.confirmDeletion
    defer { AIWorkspaceTools.confirmDeletion = previous }
    var asked = 0
    AIWorkspaceTools.confirmDeletion = { _ in asked += 1; return .approved }
    document.session?.addText()
    let refused = await pdfTool(.manageWorkspace, ["action": "delete_file", "path": .string(url.path)], error: true)
    check(refused.stringValue?.contains("typing") == true && asked == 0, "a PDF being typed on is not deleted: \(refused)")
    check(FileManager.default.fileExists(atPath: url.path), "the file is still there")
    document.session?.finishEditing()
    checkEqual(document.session?.isLocked, false, "a refused delete leaves the PDF editable")
    AIWorkspaceTools.confirmDeletion = { _ in asked += 1; return .declined }
    _ = await pdfTool(.manageWorkspace, ["action": "delete_file", "path": .string(url.path)], error: true)
    check(asked == 1 && FileManager.default.fileExists(atPath: url.path), "the user can still say no")
    document.close()
}

@MainActor
private func pdfTool(_ tool: MCPToolName, _ arguments: JSONValue = [:], error: Bool = false) async -> JSONValue {
    let response = await AIToolRouter.shared.handle(.init(tool: tool.rawValue, arguments: arguments, client: "check"))
    let text = response["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
    checkEqual(response["isError"]?.boolValue, error, "\(tool.rawValue): \(text)")
    return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
}

/// 和标签页关闭时一样问文档能不能关。
@MainActor
private final class PDFCloseProbe: NSObject {
    private var answer: Bool?

    static func canClose(_ document: NSDocument) async -> Bool {
        let probe = PDFCloseProbe()
        document.canClose(withDelegate: probe, shouldClose: #selector(document(_:shouldClose:contextInfo:)), contextInfo: nil)
        let end = ContinuousClock.now + .seconds(5)
        while probe.answer == nil, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(10)) }
        return probe.answer ?? false
    }

    @objc func document(_ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) { answer = shouldClose }
}
