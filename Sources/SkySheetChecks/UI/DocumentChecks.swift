import AppKit
import ObjectiveC.runtime
import SkySheetCore
import SkySheetFiles

@MainActor
func closeDecisionChecks() {
    group("mac: commit, undo and reopen an autosaved workbook with its intermediate steps") {
        let folder = try makeTemporaryDirectory()
        let url = folder.appendingPathComponent("Autosave.xlsx")
        try FileManager.default.copyItem(at: fixtureURL("IronCalc/arithmetic.xlsx"), to: url)
        let history = WorkbookHistory(file: url, root: folder.appendingPathComponent("History"))
        let backups = BackupStore(root: folder.appendingPathComponent("Backup"))
        func open() throws -> WorkbookDocument {
            let doc = WorkbookDocument()
            doc.fileURL = url
            doc.fileType = WorkbookDocument.xlsxType
            try doc.read(from: url, ofType: WorkbookDocument.xlsxType)
            doc.makeWindowControllers()
            if let loaded = doc.loaded { doc.attachAutosave(url: url, loaded: loaded, history: history, backups: backups) }
            return doc
        }
        let doc = try open()
        guard let session = doc.session else { return fail("no document session") }
        let a1 = CellAddress(row: 0, column: 0)
        session.select(a1)
        for text in ["7", "9"] {
            session.beginEditing(.typing, text: text)
            session.commitEditing(groupUndo: true)
        }
        doc.finishAutosave()
        checkEqual(try LoadedWorkbook(contentsOf: url).workbook.sheets[0].cells[a1]?.value, .number(9), "real document autosaved")
        doc.undoManager?.undo()
        doc.finishAutosave()
        checkEqual(try LoadedWorkbook(contentsOf: url).workbook.sheets[0].cells[a1]?.value, .number(7), "undo also saved")
        doc.close()
        let reopened = try open()
        defer { reopened.close() }
        let versions = try history.versions()
        checkEqual(versions.count, 4, "initial version, both edits and undo")
        guard versions.count == 4 else { return }
        try reopened.restoreVersion(versions[1])
        reopened.finishAutosave()
        checkEqual(try LoadedWorkbook(contentsOf: url).workbook.sheets[0].cells[a1]?.value, .number(9), "restored after document was closed and reopened")
        checkEqual(try history.versions().count, 5, "restore has its own step")
        guard let editing = reopened.session else { return fail("no reopened session") }
        let author = AIAuthorship.Mark.Author.ai(client: "Test", model: nil)
        let role = SheetRole.ai(AIAuthorship(created: .init(author, date: Date(timeIntervalSince1970: 1))))
        // 真机上自动保存回执能先于 AppKit 的撤销组关闭到达，关窗时仍应认得这版已在磁盘上。
        try AIUndoGrouping.step(reopened.undoManager) {
            try editing.apply("AI: Add Sheet", author: author) { _ = try $0.addSheet(named: "Analysis", role: role) }
            reopened.finishAutosave()
        }
        check(!reopened.isDocumentEdited && reopened.undoManager?.canUndo == true, "a late undo-group close preserves undo without asking to save again")
        check(try LoadedWorkbook(contentsOf: url).workbook.sheetIndex(named: "Analysis") != nil, "AI edits autosave like the user's")
        let withAI = try history.versions()
        checkEqual(withAI.first?.title, "AI: Add Sheet", "AI edit is recorded")
        check(withAI.count > 1 && WorkbookHistory.restoreLabel(at: 1, in: withAI).contains("Before AI edits"),
              "history identifies the state before the AI round")
        let external = Data("Changed by another process".utf8)
        try external.write(to: url, options: .atomic)
        editing.select(a1)
        editing.beginEditing(.typing, text: "42")
        editing.commitEditing(groupUndo: true)
        reopened.finishAutosave()
        check(reopened.lastSaveIssue != nil && reopened.isDocumentEdited, "a failed autosave still requires a close decision")
        checkEqual(try Data(contentsOf: url), external, "the external version is preserved")
    }
    group("ui-40: the bottom bar and get_status report the same save state") {
        let folder = try makeTemporaryDirectory()
        let url = folder.appendingPathComponent("State.xlsx")
        try FileManager.default.copyItem(at: fixtureURL("IronCalc/arithmetic.xlsx"), to: url)
        let original = try Data(contentsOf: url)
        let doc = WorkbookDocument()
        doc.fileURL = url
        doc.fileType = WorkbookDocument.xlsxType
        try doc.read(from: url, ofType: WorkbookDocument.xlsxType)
        doc.makeWindowControllers()
        defer { doc.close() }
        guard let session = doc.session, let loaded = doc.loaded else { return fail("no document session") }
        doc.attachAutosave(url: url, loaded: loaded, history: WorkbookHistory(file: url, root: folder.appendingPathComponent("History")),
                           backups: BackupStore(root: folder.appendingPathComponent("Backup")))
        /// 底栏的字和 get_status 里这份工作簿的三个字段一起比。
        @MainActor func expect(_ document: WorkbookDocument, bar: String?, _ state: String, unsaved: Bool, error: String? = nil,
                               _ what: String) {
            let status = AIWorkbookTools.summary(document, current: true)
            checkEqual(document.session?.saveState.label, bar, "bottom bar: \(what)")
            checkEqual(status["save_state"]?.stringValue, state, "get_status save_state: \(what)")
            checkEqual(status["unsaved_changes"]?.boolValue, unsaved, "get_status unsaved_changes: \(what)")
            checkEqual(status["save_error"]?.stringValue, error, "get_status save_error: \(what)")
        }
        @MainActor func type(_ text: String) {
            session.select(CellAddress(row: 0, column: 0))
            session.beginEditing(.typing, text: text)
            session.commitEditing(groupUndo: true)
        }
        expect(doc, bar: nil, "saved", unsaved: false, "just opened")
        // 回执要等主线程空下来才到，这里还没让出主线程：一定是「正在存」。
        type("7")
        expect(doc, bar: "Saving…", "saving", unsaved: true, "edit not in the file yet")
        doc.finishAutosave()
        expect(doc, bar: "Saved", "saved", unsaved: false, "edit written")
        // AI 的改动走同一条路，不再有「等 ⌘S」的中间状态。
        let author = AIAuthorship.Mark.Author.ai(client: "Test", model: nil)
        let role = SheetRole.ai(AIAuthorship(created: .init(author, date: Date(timeIntervalSince1970: 1))))
        try session.apply("AI: Add Sheet", author: author, groupUndo: true) { _ = try $0.addSheet(named: "Review", role: role) }
        expect(doc, bar: "Saving…", "saving", unsaved: true, "AI edit not in the file yet")
        doc.finishAutosave()
        expect(doc, bar: "Saved", "saved", unsaved: false, "AI edit written without ⌘S")
        // 别的程序换掉了文件：存不进去，两边给同一个原因。
        try original.write(to: url, options: .atomic)
        type("9")
        doc.finishAutosave()
        let reason = WorkbookAutosave.Issue.externalChange.localizedDescription
        expect(doc, bar: "Couldn't save · \(reason)", "failed", unsaved: true, error: reason, "another app changed the file")
        // 选了重新载入：窗口里就是文件里的内容，两边都不能还说没存成。
        try doc.revert(toContentsOf: url, ofType: WorkbookDocument.xlsxType)
        expect(doc, bar: nil, "saved", unsaved: false, "reloaded after the failure")

        // 从恢复副本打开的没有自己的文件，自动保存没有地方写：改之前、改之后都是没存。
        let recovered = WorkbookDocument()
        recovered.fileType = WorkbookDocument.xlsxType
        try recovered.read(from: url, ofType: WorkbookDocument.xlsxType)
        recovered.makeWindowControllers()
        defer { recovered.close() }
        let unsavedLabel = "Not saved yet · ⌘S to choose a location"
        expect(recovered, bar: unsavedLabel, "unsaved", unsaved: true, "recovered copy without a file")
        recovered.session?.apply("Edit", groupUndo: true) { $0.sheets[0].cells[CellAddress(row: 0, column: 0)] = Cell(value: .number(3)) }
        recovered.finishAutosave()
        expect(recovered, bar: unsavedLabel, "unsaved", unsaved: true, "edited recovered copy")
        // 选了位置却写不进去：两边都说没存成和原因。
        let missing = folder.appendingPathComponent("No such folder/State.xlsx")
        @MainActor func saveAs(_ document: WorkbookDocument) -> (any Error)? {
            var outcome: Result<Void, any Error>?
            document.save(to: missing, ofType: WorkbookDocument.xlsxType, for: .saveAsOperation) { error in
                outcome = error.map { .failure($0) } ?? .success(())
            }
            let deadline = Date(timeIntervalSinceNow: 10)
            while outcome == nil, Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }
            guard case .failure(let error) = outcome else { return nil }
            return error
        }
        if let error = saveAs(recovered) {
            expect(recovered, bar: "Couldn't save · \(error.localizedDescription)", "failed", unsaved: true,
                   error: error.localizedDescription, "first save of a recovered copy failed")
        } else {
            fail("saving into a missing folder didn't report an error")
        }
        // 自己的文件好好的，只是另存到别处没成：不能说这份没存。
        check(saveAs(doc) != nil, "Save As into a missing folder fails")
        expect(doc, bar: nil, "saved", unsaved: false, "a failed Save As elsewhere leaves the document's own state")
    }
    group("ui-41: a .csv with more than one sheet says the file holds only one") {
        let folder = try makeTemporaryDirectory()
        let url = folder.appendingPathComponent("State.csv")
        try Data("a,b\n1,2\n".utf8).write(to: url)
        let doc = WorkbookDocument()
        doc.fileURL = url
        doc.fileType = WorkbookDocument.csvType
        try doc.read(from: url, ofType: WorkbookDocument.csvType)
        doc.makeWindowControllers()
        defer { doc.close() }
        guard let session = doc.session, let loaded = doc.loaded else { return fail("no document session") }
        doc.attachAutosave(url: url, loaded: loaded, history: WorkbookHistory(file: url, root: folder.appendingPathComponent("History")),
                           backups: BackupStore(root: folder.appendingPathComponent("Backup")))
        @MainActor func expect(bar: String?, note: Bool, _ what: String) {
            let status = AIWorkbookTools.summary(doc, current: true)
            checkEqual(session.saveState.label, bar, "bottom bar: \(what)")
            checkEqual(status["save_state"]?.stringValue, "saved", "get_status save_state: \(what)")
            checkEqual(status["save_note"]?.stringValue?.contains("save_copy"), note ? true : nil, "get_status save_note: \(what)")
        }
        expect(bar: nil, note: false, "one sheet, just opened")
        let author = AIAuthorship.Mark.Author.ai(client: "Test", model: nil)
        let role = SheetRole.ai(AIAuthorship(created: .init(author, date: Date(timeIntervalSince1970: 1))))
        try session.apply("AI: Add Sheet", author: author, groupUndo: true) { _ = try $0.addSheet(named: "Result", role: role) }
        doc.finishAutosave()
        expect(bar: "Saved · this file holds only one sheet", note: true, "AI sheet added")
        doc.undoManager?.undo()
        doc.finishAutosave()
        expect(bar: "Saved", note: false, "back to one sheet")
    }
    group("ui-22: close decision sees the real document undo manager's dirty state") {
        let session = SheetSession(workbook: Workbook(sheets: [Sheet(id: 1, name: "Main")]))
        let document = WorkbookDocument()
        document.session = session
        session.undoManager = document.undoManager
        check(!document.isDocumentEdited, "document starts clean")
        session.beginEditing(.typing, text: "before close decision")
        let delegate = CloseDecisionProbe()
        let queried = observeCloseDirty(document) {
            document.canClose(withDelegate: delegate, shouldClose: #selector(CloseDecisionProbe.document(_:shouldClose:contextInfo:)), contextInfo: nil)
        }
        check(queried.contains(true), "NSDocument sees dirty=true before deciding whether to ask for a save")
        checkEqual(document.undoManager?.groupingLevel, 0, "pending undo group is closed synchronously")
        check(document.isDocumentEdited, "real document knows about its only change")
        checkEqual(delegate.valueAtDecision, .text("before close decision"), "close delegate sees committed input")
        check(delegate.editingEnded, "editing ends before close decision")
        // 主断言已能判红；旧实现遗留自动组时不继续登记，以免系统吞掉异常让整个自检挂住。
        guard document.undoManager?.groupingLevel == 0 else { return }
        let revision = session.revision
        session.commitEditing()
        checkEqual(session.revision, revision, "repeat commit does not duplicate the edit")
        document.undoManager?.undo()
        check(!document.isDocumentEdited, "undo returns the document to clean without double counting")
        checkEqual(session.sheet.cells[CellAddress(a1: "A1")!]?.value, nil, "undo removes only pending input")
        document.undoManager?.redo()
        check(document.isDocumentEdited, "redo restores dirty state")
        // 保存确认可以取消；继续输入和再次关窗必须仍能登记撤销，不能留下已手动结束的事件组。
        session.beginEditing(.typing, text: "continued input")
        session.commitEditing()
        let retried = observeCloseDirty(document) {
            document.canClose(withDelegate: delegate, shouldClose: #selector(CloseDecisionProbe.document(_:shouldClose:contextInfo:)), contextInfo: nil)
        }
        check(retried.contains(true), "repeated close still observes the continued edit")
        document.undoManager?.undo()
        checkEqual(session.sheet.cells[CellAddress(a1: "A1")!]?.value, .text("before close decision"), "continued typing remains a separate undo step")
        document.undoManager?.undo()
        check(!document.isDocumentEdited, "undoing both edits returns to clean")
    }
    group("ui-22: unchanged pending input leaves a clean document clean") {
        let document = WorkbookDocument()
        let session = SheetSession(workbook: Workbook(sheets: [Sheet(id: 1, name: "Main")]))
        document.session = session
        session.undoManager = document.undoManager
        session.beginEditing(.editing)
        let delegate = CloseDecisionProbe()
        let queried = observeCloseDirty(document) {
            document.canClose(withDelegate: delegate, shouldClose: #selector(CloseDecisionProbe.document(_:shouldClose:contextInfo:)), contextInfo: nil)
        }
        check(!queried.isEmpty && queried.allSatisfy { !$0 }, "no-op input never asks for a save")
        check(!document.isDocumentEdited, "no-op commit stays clean")
    }
    group("ui-22: alternate spelling of the same number does not create a dirty empty group") {
        let document = WorkbookDocument()
        let address = CellAddress(a1: "A1")!
        var sheet = Sheet(id: 1, name: "Main")
        sheet.cells[address] = Cell(value: .number(1))
        let session = SheetSession(workbook: Workbook(sheets: [sheet]))
        document.session = session
        session.undoManager = document.undoManager
        session.beginEditing(.typing, text: "1.0")
        let delegate = CloseDecisionProbe()
        let queried = observeCloseDirty(document) {
            document.canClose(withDelegate: delegate, shouldClose: #selector(CloseDecisionProbe.document(_:shouldClose:contextInfo:)), contextInfo: nil)
        }
        check(!queried.isEmpty && queried.allSatisfy { !$0 }, "equivalent parsed value never asks for a save")
        check(!document.isDocumentEdited, "equivalent parsed value stays clean")
        checkEqual(session.revision, 0, "equivalent parsed value makes no revision")
    }
    group("ui-29: quitting commits pending editor text before documents are filtered") {
        // 退出时系统先问 hasEditedDocuments，只对标脏的文档调 canClose；只有编辑框里有字的文档必须在这一问之前提交。
        // 走 Objective-C 派发（静态类型是 NSDocumentController），和 AppKit 调它的方式一样。
        let controller: NSDocumentController = NSDocumentController.shared
        check(controller is WorkbookDocumentController, "shared document controller is the subclass (created before any document)")
        let address = CellAddress(a1: "A1")!
        for text in ["", "typed before quit"] {
            let document = WorkbookDocument()
            let session = SheetSession(workbook: Workbook(sheets: [Sheet(id: 1, name: "Main")]))
            document.session = session
            session.undoManager = document.undoManager
            controller.addDocument(document)
            defer { controller.removeDocument(document) }
            session.beginEditing(.typing, text: text)
            let changed = !text.isEmpty
            checkEqual(controller.hasEditedDocuments, changed, "quit sees pending input [\(text)]")
            check(session.editing == nil, "pending editor is committed before quit decides [\(text)]")
            checkEqual(document.isDocumentEdited, changed, "dirty state matches pending input [\(text)]")
            checkEqual(document.undoManager?.groupingLevel, 0, "undo group closed synchronously [\(text)]")
            guard changed, document.undoManager?.groupingLevel == 0 else {
                check(document.undoManager?.canUndo == false, "unchanged input leaves no undo step")
                continue
            }
            checkEqual(session.sheet.cells[address]?.value, .text(text), "pending text is in the workbook")
            document.undoManager?.undo()
            check(!document.isDocumentEdited && document.undoManager?.canUndo == false, "one undo returns to clean")
        }
    }
}

/// 先记录系统真正读到的值，只对当前测试文档回答 false 以抑制保存框；不替换提交、撤销和 canClose。
@MainActor
private func observeCloseDirty(_ document: NSDocument, _ body: () -> Void) -> [Bool] {
    let selector = NSSelectorFromString("isDocumentEdited")
    let method = class_getInstanceMethod(NSDocument.self, selector)!
    let previous = method_getImplementation(method)
    typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
    let original = unsafeBitCast(previous, to: Getter.self)
    var queried: [Bool] = []
    let block: @convention(block) (AnyObject) -> Bool = { target in
        MainActor.assumeIsolated {
            let actual = original(target, selector)
            guard target === document else { return actual }
            queried.append(actual)
            return false
        }
    }
    let replacement = imp_implementationWithBlock(block)
    method_setImplementation(method, replacement)
    defer { method_setImplementation(method, previous); imp_removeBlock(replacement) }
    body()
    return queried
}

@MainActor
private final class CloseDecisionProbe: NSObject {
    var valueAtDecision: CellValue?
    var editingEnded = false
    @objc func document(_ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) {
        let session = (document as? WorkbookDocument)?.session
        valueAtDecision = session?.sheet.cells[CellAddress(a1: "A1")!]?.value
        editingEnded = session?.editing == nil
    }
}
