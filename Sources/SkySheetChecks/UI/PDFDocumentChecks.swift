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
        try await pdfUnconfirmedChecks(folder)
        try await pdfRealChangeChecks(folder)
        try await pdfExportUIChecks(folder)
        try await pdfExportRaceChecks(folder)
        try pdfExportTargetChecks()
        try await pdfMenuChecks(folder)
        try await pdfMCPChecks(folder)
        try await pdfWindowCloseChecks(folder)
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

    // 后台读出来的结论，主线程照用，不重读一遍：能打开的文件给一个「有密码」的结论，也得照这个说。
    SkyPDFDocument.prepared[url.standardizedFileURL] = .failure(PDFSourceError.passwordProtected)
    do {
        _ = try SkyPDFDocument(contentsOf: url, ofType: DocumentKind.pdf.contentTypes[0])
        fail("the main thread read the file again")
    } catch { checkEqual((error as NSError).localizedFailureReason, PDFSourceError.passwordProtected.localizedDescription, "the reason found in the background is the one shown") }
    // 读完以后文件又变了：先打开读好的，再在后台换成新的。
    SkyPDFDocument.prepared[url.standardizedFileURL] = .success(try SkyPDFDocument.Prepared(url))
    try PDFSamples.plain(pages: 6).write(to: url)
    let late = try SkyPDFDocument(contentsOf: url, ofType: DocumentKind.pdf.contentTypes[0])
    late.makeWindowControllers()
    checkEqual(late.session?.pageSizes.count, 3, "it opens at once with what was read")
    check(await eventually { late.session?.pageSizes.count == 6 }, "and then shows the newer version")
    late.close()
}

/// 等条件成立，机器忙时慢一点不算错。
@MainActor
private func eventually(_ limit: Duration = .seconds(20), _ ready: () throws -> Bool) async rethrows -> Bool {
    let end = ContinuousClock.now + limit
    while try !ready() {
        guard ContinuousClock.now < end else { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

@MainActor
private func exportRequest(_ document: SkyPDFDocument) throws -> PDFExportRequest {
    guard let session = document.session, let bytes = document.snapshot?.bytes else { throw CocoaError(.fileReadUnknown) }
    return PDFExportRequest(session: session, source: bytes)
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

/// 打字途中「崩溃」、原文件变了还没确认就关掉：重开都要接得上。
@MainActor
private func pdfUnconfirmedChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: unfinished typing and unconfirmed positions"
    let url = folder.appendingPathComponent("Chapters.pdf")
    let long = try PDFSamples.plain(pages: 10), short = try PDFSamples.plain(pages: 2, size: CGSize(width: 300, height: 400))
    try long.write(to: url)
    var document = try await openPDF(url)
    document.session?.page = 8
    document.session?.addText()
    document.session?.setEditingText("half a sent")
    func drafted(_ source: Data) throws -> String? {
        guard case .text(let text) = try SkyPDFDocument.draftStore.load(for: url, source: source)?.markups.first?.content else { return nil }
        return text.string
    }
    check(try await eventually { try drafted(long) == "half a sent" }, "text still being typed is already on disk")
    check(document.session?.isEditingText == true, "while the user goes on typing")
    document.session?.finishEditing()
    let far = document.session?.markups[0]
    checkEqual(far?.page, 8)
    check(document.finishDraft(), "the draft is saved")

    try short.write(to: url)
    try await document.reload(from: url, backups: BackupStore(root: folder.appendingPathComponent("Backups")))
    check(document.tab?.sourceChanged == true, "the user is asked to check positions")
    checkEqual(document.session?.markups[0].page, 1, "the addition is shown on a page that exists")
    document.session?.page = 0
    document.session?.addText()
    document.session?.finishEditing()
    let added = document.session?.markups[1]
    document.close()
    document = try await openPDF(url)
    check(document.tab?.sourceChanged == true, "closing without confirming does not count as confirming")
    checkEqual(document.session?.draftMarkups, [far, added].compactMap { $0 }, "the original page and position are still known")
    document.close()
    try long.write(to: url)
    document = try await openPDF(url)
    checkEqual(document.session?.markups, [far, added].compactMap { $0 }, "with the original file back, everything is where it was")
    check(document.tab?.sourceChanged == false, "and there is nothing left to ask")

    // 开着的时候换来换去也一样。
    try short.write(to: url)
    try await document.reload(from: url, backups: BackupStore(root: folder.appendingPathComponent("Backups")))
    try long.write(to: url)
    try await document.reload(from: url, backups: BackupStore(root: folder.appendingPathComponent("Backups")))
    checkEqual(document.session?.markups[0], far)
    check(document.tab?.sourceChanged == false, "the reminder goes away when the file changes back")
    try short.write(to: url)
    try await document.reload(from: url, backups: BackupStore(root: folder.appendingPathComponent("Backups")))
    document.acceptChangedSource()
    let accepted = document.session?.markups
    document.close()
    document = try await openPDF(url)
    check(document.tab?.sourceChanged == false && document.session?.markups == accepted, "after confirming, the shown positions are kept and nothing is asked")
    document.close()
}

/// 不走捷径：别的程序真的改名、真的改内容，等系统的通知送到。
@MainActor
private func pdfRealChangeChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: real renames and edits by another program"
    let url = folder.appendingPathComponent("Watched.pdf")
    try PDFSamples.plain(pages: 2).write(to: url)
    var document = try await openPDF(url)
    document.session?.addText()
    document.session?.finishEditing()
    let markups = document.session?.markups
    check(document.finishDraft(), "the draft is saved")
    let renamed = folder.appendingPathComponent("Watched and renamed.pdf")
    checkEqual(runTool("/bin/mv", [url.path, renamed.path]), 0)
    check(await eventually { document.fileURL?.lastPathComponent == renamed.lastPathComponent }, "the document follows a rename by another program")
    let bytes = document.snapshot?.bytes ?? Data()
    check(try await eventually { try SkyPDFDocument.draftStore.load(for: renamed, source: bytes)?.markups.count == 1 }, "and so does the draft")

    let replacement = folder.appendingPathComponent("Replacement.pdf")
    try PDFSamples.plain(pages: 7).write(to: replacement)
    checkEqual(runTool("/bin/cp", [replacement.path, renamed.path]), 0)
    check(await eventually { document.session?.pageSizes.count == 7 }, "the page count follows an edit by another program (\(document.session?.pageSizes.count ?? 0))")
    check(document.tab?.sourceChanged == true, "and the user is asked to check positions")
    document.close()
    document = try await openPDF(renamed)
    checkEqual(document.session?.markups, markups, "the additions are still there")
    document.close()
}

/// 整窗关闭：和用户点窗口左上角的红点走同一条路。
@MainActor
private func pdfWindowCloseChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: closing the workspace window"
    let url = folder.appendingPathComponent("Closing.pdf")
    let original = try PDFSamples.plain(pages: 1)
    try original.write(to: url)
    let workspace = WorkspaceWindowController.shared
    guard let window = workspace.window else { return fail("no workspace window") }
    func openInWorkspace() async throws -> SkyPDFDocument {
        let document = try await openPDF(url)
        guard let tab = document.tab else { throw CocoaError(.fileReadUnknown) }
        workspace.host(document, viewController: PDFViewController(tab: tab))
        return document
    }
    func isOpen(_ document: NSDocument) -> Bool { NSDocumentController.shared.documents.contains { $0 === document } }
    let drafts = SkyPDFDocument.draftStore.root

    var document = try await openInWorkspace()
    document.session?.addText()
    document.session?.setEditingText("typed as the window closes")
    check(!workspace.windowShouldClose(window), "the window waits for its documents")
    check(await eventually { !isOpen(document) && !workspace.contains(document) }, "then everything closes")
    document = try await openInWorkspace()
    if case .text(let text) = document.session?.markups.first?.content { checkEqual(text.string, "typed as the window closes") }
    else { fail("the last typed text is gone") }

    // 草稿存不下去：先问，用户说不关就什么都不关。
    try FileManager.default.removeItem(at: drafts)
    try Data("in the way".utf8).write(to: drafts)
    var asked = 0, answer = false
    SkyPDFDocument.confirmDiscard = { _, _, reply in asked += 1; reply(answer) }
    document.session?.addText()
    document.session?.finishEditing()
    _ = workspace.windowShouldClose(window)
    check(await eventually { asked == 1 }, "unsaved additions are asked about")
    try await Task.sleep(for: .milliseconds(200))
    check(isOpen(document) && workspace.contains(document), "and the window stays when the user cancels")
    answer = true
    _ = workspace.windowShouldClose(window)
    check(await eventually { !isOpen(document) }, "closing anyway closes it")
    checkEqual(asked, 2)
    try FileManager.default.removeItem(at: drafts)
    checkEqual(try Data(contentsOf: url), original)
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
    var exported = await document.export(try exportRequest(document), pages: nil, to: PDFExportTarget(target))
    check(exported, "export succeeds: \(String(describing: document.tab?.exportResult))")
    checkEqual(PDFDocument(url: target)?.pageCount, 3)
    check(PDFDocument(url: target)?.page(at: 0)?.string?.contains("Signed at the pier") == true, "text still being typed is exported too")
    exported = await document.export(try exportRequest(document), pages: [0, 2], to: PDFExportTarget(target))
    checkEqual(PDFDocument(url: target)?.pageCount, 2, "an earlier export can be replaced")

    let link = folder.appendingPathComponent("Sneaky.pdf"), hard = folder.appendingPathComponent("Hard.pdf")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
    try FileManager.default.linkItem(at: url, to: hard)
    for blocked in [url, link, hard, folder.appendingPathComponent("EXPORT ME.pdf")] {
        exported = await document.export(try exportRequest(document), pages: nil, to: PDFExportTarget(blocked))
        check(!exported, "\(blocked.lastPathComponent) is the original and must be refused")
        if case .failure(let failure) = document.tab?.exportResult {
            checkEqual(failure.reason, PDFExportError.wouldReplaceSource.localizedDescription)
        }
        checkEqual(try Data(contentsOf: url), original, "after trying \(blocked.lastPathComponent)")
    }
    exported = await document.export(try exportRequest(document), pages: nil, to: PDFExportTarget(folder.appendingPathComponent("Missing folder/Out.pdf")))
    check(!exported, "a failed write is reported")
    if case .failure(let failure) = document.tab?.exportResult { check(!failure.reason.isEmpty, "with a reason") }
    else { fail("the failure is shown to the user") }
    try FileManager.default.removeItem(at: hard)
}

/// 导出途中目标位置起了变化，或者原文件换了版本：都不能照旧写下去。
@MainActor
private func pdfExportRaceChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf: the export target or the original changes midway"
    let url = folder.appendingPathComponent("Racing.pdf")
    let original = try PDFSamples.plain(pages: 2)
    try original.write(to: url)
    let document = try await openPDF(url)
    defer { document.close() }
    document.session?.addText()
    document.session?.finishEditing()
    let stranger = Data("someone else's file".utf8)
    func failure() -> String { if case .failure(let failure) = document.tab?.exportResult { failure.reason } else { "" } }

    // 面板确认时没有这个文件，画完时有了。
    let out = folder.appendingPathComponent("Out.pdf")
    var target = PDFExportTarget(out)
    try stranger.write(to: out)
    var done = await document.export(try exportRequest(document), pages: nil, to: target)
    check(!done && failure().contains("Out.pdf"), "a file that appeared meanwhile is not replaced: \(failure())")
    checkEqual(try Data(contentsOf: out), stranger)
    // 用户同意替换的是当时那份，后来又被别人存过。
    target = PDFExportTarget(out)
    let newer = Data("someone else's newer file".utf8)
    try newer.write(to: out)
    done = await document.export(try exportRequest(document), pages: nil, to: target)
    check(!done && !failure().isEmpty, "nor one that changed after the user agreed: \(failure())")
    checkEqual(try Data(contentsOf: out), newer)
    done = await document.export(try exportRequest(document), pages: nil, to: PDFExportTarget(out))
    check(done && PDFDocument(url: out)?.pageCount == 2, "agreeing to the current one replaces it: \(failure())")

    // 原 PDF 正好改成要导出的名字。通知还没到，文档手里仍是旧地址。
    let taken = folder.appendingPathComponent("Taken.pdf")
    let stamp = PDFFileStamp(url)
    target = PDFExportTarget(taken)
    try FileManager.default.moveItem(at: url, to: taken)
    do {
        try target.write(Data("exported".utf8), source: url, bytes: nil, stamp: stamp)
        fail("the renamed original was replaced")
    } catch { checkEqual(error as? PDFExportError, .wouldReplaceSource) }
    checkEqual(try Data(contentsOf: taken), original, "the original is intact under its new name")
    // 用户同意替换的文件，被改了名的原 PDF 顶替。
    let old = folder.appendingPathComponent("Old export.pdf")
    try stranger.write(to: old)
    target = PDFExportTarget(old)
    try FileManager.default.removeItem(at: old)
    try FileManager.default.moveItem(at: taken, to: old)
    do {
        try target.write(Data("exported".utf8), source: url, bytes: original, stamp: nil)
        fail("the renamed original was replaced")
    } catch { checkEqual(error as? PDFExportError, .wouldReplaceSource) }
    checkEqual(try Data(contentsOf: old), original)
    try FileManager.default.moveItem(at: old, to: url)
    let litter = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".skyfolio") }
    check(litter.isEmpty, "no temporary files are left behind: \(litter)")

    // 提示、选页说的是旧的那份，原文件换了：不写，请用户重新看一遍。
    let request = try exportRequest(document)
    document.exportPDF(nil)
    let shown = document.tab?.exportRequest
    check(shown != nil && shown?.afterChange == false, "the export options open")
    try PDFSamples.plain(pages: 5).write(to: url)
    try await document.reload(from: url, backups: BackupStore(root: folder.appendingPathComponent("Backups")))
    check(document.tab?.exportRequest?.id != shown?.id && document.tab?.exportRequest?.afterChange == true, "open options start over with the new version")
    checkEqual(document.tab?.exportRequest?.pageCount, 5)
    document.tab?.exportRequest = nil
    let stale = folder.appendingPathComponent("Stale.pdf")
    done = await document.export(request, pages: [1], to: PDFExportTarget(stale))
    check(!done && !FileManager.default.fileExists(atPath: stale.path), "choices made for the old version write nothing")
    check(document.tab?.exportRequest?.afterChange == true, "and the user is asked again")
    document.tab?.exportRequest = nil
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

    // 草稿存不下去时不删：文件从废纸篓放回来，标注也回不来了。
    let drafts = SkyPDFDocument.draftStore.root
    AIWorkspaceTools.confirmDeletion = { _ in asked += 1; return .approved }
    try FileManager.default.removeItem(at: drafts)
    try Data("in the way".utf8).write(to: drafts)
    document.session?.addText()
    document.session?.finishEditing()
    let unsaved = await pdfTool(.manageWorkspace, ["action": "delete_file", "path": .string(url.path)], error: true)
    check(unsaved.stringValue?.contains("could not be saved") == true && asked == 1, "a PDF whose additions are not saved is not deleted: \(unsaved)")
    check(FileManager.default.fileExists(atPath: url.path), "nothing was deleted")
    try FileManager.default.removeItem(at: drafts)
    document.retryDraft()
    check(document.finishDraft(), "the draft can be saved again")

    // 用户同意：真的进废纸篓，标签关掉，草稿留着，放回来还在。
    let bytes = try Data(contentsOf: url), markups = document.session?.markups
    let trashed = await pdfTool(.manageWorkspace, ["action": "delete_file", "path": .string(url.path)])
    checkEqual(trashed["trashed"]?.boolValue, true)
    check(asked == 2 && !FileManager.default.fileExists(atPath: url.path), "the file is gone from the project")
    check(!NSDocumentController.shared.documents.contains { $0 === document }, "and its document is closed")
    guard let trash = trashed["trash_path"]?.stringValue else { return fail("no trash path") }
    checkEqual(try Data(contentsOf: URL(fileURLWithPath: trash)), bytes, "the Trash holds the same bytes")
    try FileManager.default.moveItem(atPath: trash, toPath: url.path)
    let restored = try await openPDF(url)
    checkEqual(restored.session?.markups, markups, "putting it back brings the additions back")
    restored.close()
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
