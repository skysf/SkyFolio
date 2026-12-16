import AppKit
import SkyDocs
import SkyMarkdown
import SkySheetFiles
import SkyText
import UniformTypeIdentifiers

@objc(MarkdownDocument)
final class MarkdownDocument: ReadOnlyDocument {
    private(set) var source: OriginalText?
    private(set) var editor: MarkdownEditorController?
    private(set) var revision = 0
    private var writer: TextAutosave?
    private var latest: UUID?
    private var saveError: (any Error)?
    private var previewTask: Task<Void, Never>?
    private var presentingConflict = false
    private(set) var isEditingLocked = false

    func lockEditing(_ lock: Bool) {
        isEditingLocked = lock
        editor?.textView.isEditable = !lock
    }

    var recoveryID = UUID()
    var recoveredFrom: URL?
    var recoveredRevision: Int?
    var recoveringRevision: Int?

    nonisolated override class var writableTypes: [String] { DocumentKind.markdown.contentTypes }
    override class var autosavesInPlace: Bool { false }
    override var isDocumentEdited: Bool { latest != nil || (fileURL == nil && source != nil) || super.isDocumentEdited }
    override var reloadBaseline: Data? { writer?.lastSaved.bytes ?? snapshot?.bytes }
    override var canReload: Bool { !isDocumentEdited && editor?.textView.hasMarkedText() != true }

    override var windowForSheet: NSWindow? {
        WorkspaceWindowController.shared.contains(self) ? WorkspaceWindowController.shared.window : super.windowForSheet
    }

    override func writableTypes(for saveOperation: NSDocument.SaveOperationType) -> [String] { Self.writableTypes }

    override func makeWindowControllers() {
        guard let snapshot, let original = snapshot.source, let url = fileURL ?? recoveredFrom else { return }
        source = original
        if fileURL != nil { attachWriter(to: url, source: original) }
        let editor = MarkdownEditorController(document: self)
        markdownPreview = editor.preview
        self.editor = editor
        undoManager?.levelsOfUndo = 100
        editor.updateSource(original.text)
        host(editor)
        editor.loadPreview(snapshot.markdown, from: url)
    }

    func replaceSource(_ next: OriginalText, title: String, aiRound: UUID? = nil, fromEditor: Bool = false) {
        guard !isEditingLocked, let previous = source, previous.bytes != next.bytes || previous.format != next.format else { return }
        AIUndoGrouping.step(undoManager) {
            undoManager?.registerUndo(withTarget: self) { document in
                MainActor.assumeIsolated { document.replaceSource(previous, title: title) }
            }
            undoManager?.setActionName(title)
            source = next
            revision += 1
            if !fromEditor { editor?.updateSource(next.text) }
            submit(next, title: title, aiRound: aiRound)
            schedulePreview()
        }
    }

    /// 预览可以慢半拍；MCP 读的是这一刻的快照，用同一个解析入口。
    func currentContent() throws -> MarkdownDocumentContent {
        guard let source else { throw DocumentReadError.unreadableText }
        if let snapshot, snapshot.bytes == source.bytes, snapshot.source?.format == source.format,
           let markdown = snapshot.markdown { return markdown }
        let content = try MarkdownReader.read(source)
        snapshot = Snapshot(bytes: source.bytes, model: content.model, markdown: content, source: source)
        return content
    }

    private func schedulePreview() {
        previewTask?.cancel()
        guard let source else { return }
        let revision = revision
        previewTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .utility) { Result { try MarkdownReader.read(source) } }.value
            guard let self, self.revision == revision, !Task.isCancelled else { return }
            let content = try? result.get()
            snapshot = Snapshot(bytes: source.bytes, model: content?.model ?? DocumentModel(blocks: []),
                                markdown: content, source: source)
            if let url = fileURL ?? recoveredFrom { editor?.loadPreview(content, from: url) }
        }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(save(_:)), #selector(saveAs(_:)): return source != nil
        case #selector(saveTo(_:)): return false
        case #selector(revertToSaved(_:)): return fileURL != nil && isDocumentEdited
        default: return super.validateUserInterfaceItem(item)
        }
    }

    private func attachWriter(to url: URL, source: OriginalText) {
        writer = TextAutosave(url: url, source: source, history: WorkbookHistory(file: url), presenter: self)
        latest = nil
        saveError = nil
        editor?.showSaveIssue(nil)
    }

    private func submit(_ text: OriginalText, title: String, aiRound: UUID?) {
        guard let fileURL else { return }
        if writer == nil { attachWriter(to: fileURL, source: snapshot?.source ?? text) }
        if let writer, writer.url.standardizedFileURL != fileURL.standardizedFileURL {
            finishAutosave()
            attachWriter(to: fileURL, source: writer.lastSaved)
        }
        let change = TextAutosave.Change(title, source: text, aiRound: aiRound)
        latest = change.id
        writer?.submit(change) { [weak self] in self?.accept($0) }
        WorkspaceWindowController.shared.refreshTab(for: self)
    }

    func finishAutosave() {
        if latest != nil, let receipt = writer?.flush() { accept(receipt) }
    }

    private func accept(_ receipt: TextAutosave.Receipt) {
        guard latest == receipt.id else { return }
        saveError = receipt.error
        editor?.showSaveIssue(receipt.error)
        if receipt.error == nil {
            latest = nil
            fileModificationDate = try? fileURL?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            updateChangeCount(.changeCleared)
            RecoveryCoordinator.shared.forget(self)
        }
        WorkspaceWindowController.shared.refreshTab(for: self)
    }

    override func save(withDelegate delegate: Any?, didSave selector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        editor?.commitText()
        finishAutosave()
        if fileURL == nil {
            chooseNewFile { self.report($0, to: delegate, selector, contextInfo) }
        } else if let conflict = saveError as? TextAutosave.Conflict {
            resolve(conflict) { self.report($0, to: delegate, selector, contextInfo) }
        } else {
            if let saveError { presentError(saveError) }
            report(saveError == nil && !isDocumentEdited, to: delegate, selector, contextInfo)
        }
    }

    override func saveAs(_ sender: Any?) { chooseNewFile { _ in } }

    override func save(to url: URL, ofType typeName: String, for operation: NSDocument.SaveOperationType,
                       completionHandler: @escaping (Error?) -> Void) {
        editor?.commitText()
        finishAutosave()
        guard Self.writableTypes.contains(typeName), let source else {
            return completionHandler(CocoaError(.fileWriteUnknown))
        }
        if operation == .saveOperation, fileURL?.standardizedFileURL == url.standardizedFileURL {
            return completionHandler(saveError)
        }
        guard operation == .saveAsOperation else { return completionHandler(CocoaError(.userCancelled)) }
        do {
            try TextAutosave.saveNew(source, to: url, history: WorkbookHistory(file: url))
            fileURL = url
            fileType = typeName
            recoveredFrom = nil
            attachWriter(to: url, source: source)
            updateChangeCount(.changeCleared)
            RecoveryCoordinator.shared.forget(self)
            WorkspaceController.shared.recordOpen(url)
            markdownPreview?.relocate(to: url)
            WorkspaceWindowController.shared.refreshTab(for: self)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }

    private func chooseNewFile(completion: @escaping (Bool) -> Void) {
        guard let window = windowForSheet else { return completion(false) }
        let panel = NSSavePanel()
        panel.allowedContentTypes = Self.writableTypes.compactMap { UTType($0) }
        panel.directoryURL = (fileURL ?? recoveredFrom)?.deletingLastPathComponent()
        panel.nameFieldStringValue = (displayName as NSString).deletingPathExtension
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return completion(false) }
            self.save(to: url, ofType: DocumentKind.markdown.contentTypes[0], for: .saveAsOperation) { error in
                if let error { self.presentError(error) }
                completion(error == nil)
            }
        }
    }

    private func resolve(_ conflict: TextAutosave.Conflict, completion: @escaping (Bool) -> Void) {
        guard !presentingConflict, let window = windowForSheet else { return completion(false) }
        presentingConflict = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        let name = displayName ?? String(localized: "Untitled")
        alert.messageText = conflict.mayOverwrite ? String(localized: "Another app changed “\(name)”.") : conflict.localizedDescription
        alert.informativeText = String(localized: "Save As keeps both files. Overwrite backs up the other version first. Reload shows the version on disk.")
        for title in [String(localized: "Save As…"), String(localized: "Overwrite"),
                      String(localized: "Reload"), String(localized: "Cancel")] { alert.addButton(withTitle: title) }
        alert.buttons[1].isEnabled = conflict.mayOverwrite
        alert.beginSheetModal(for: window) { answer in
            self.presentingConflict = false
            switch answer {
            case .alertFirstButtonReturn: self.chooseNewFile(completion: completion)
            case .alertSecondButtonReturn:
                if let receipt = self.writer?.flush(overwriting: conflict) { self.accept(receipt) }
                if let error = self.saveError { self.presentError(error) }
                completion(self.saveError == nil)
            case .alertThirdButtonReturn:
                do { try self.reloadDiscardingEdits() }
                catch { self.presentError(error) }
                completion(self.saveError == nil)
            default: completion(false)
            }
        }
    }

    private func report(_ saved: Bool, to delegate: Any?, _ selector: Selector?, _ info: UnsafeMutableRawPointer?) {
        guard let delegate = delegate as? NSObject, let selector, delegate.responds(to: selector) else { return }
        typealias Callback = @convention(c) (NSObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?) -> Void
        unsafeBitCast(delegate.method(for: selector), to: Callback.self)(delegate, selector, self, saved, info)
    }

    func reloadDiscardingEdits() throws {
        guard let url = fileURL else { return }
        finishAutosave()
        let fresh = try load(url)
        if let previous = reloadBaseline, previous != fresh.bytes { try BackupStore().backUp(previous, of: url) }
        snapshot = fresh
        reloadedAt = Date()
        didReload(fresh, from: url)
    }

    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        try MainActor.assumeIsolated { try reloadDiscardingEdits() }
    }

    override func didReload(_ snapshot: Snapshot, from url: URL) {
        guard let original = snapshot.source else { return }
        previewTask?.cancel()
        source = original
        revision += 1
        readBlocks = []
        undoManager?.removeAllActions()
        attachWriter(to: url, source: original)
        updateChangeCount(.changeCleared)
        RecoveryCoordinator.shared.forget(self)
        editor?.updateSource(original.text)
        editor?.loadPreview(snapshot.markdown, from: url)
        WorkspaceWindowController.shared.refreshTab(for: self)
    }

    override func didRelocate(to url: URL) {
        guard let writer else { return }
        finishAutosave()
        let pending = latest != nil
        attachWriter(to: url, source: writer.lastSaved)
        if pending, let source { submit(source, title: String(localized: "Move Document"), aiRound: nil) }
    }

    override func canClose(withDelegate delegate: Any, shouldClose selector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        editor?.commitText()
        finishAutosave()
        super.canClose(withDelegate: delegate, shouldClose: selector, contextInfo: contextInfo)
    }

    override func close() {
        previewTask?.cancel()
        finishAutosave()
        RecoveryCoordinator.shared.forget(self)
        super.close()
    }

    func adoptRecovery(_ text: OriginalText, entry: RecoveryStore.Entry) throws {
        let content = try? MarkdownReader.read(text)
        snapshot = Snapshot(bytes: text.bytes, model: content?.model ?? DocumentModel(blocks: []), markdown: content, source: text)
        recoveredFrom = entry.originalPath.map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(entry.displayName)
        displayName = (entry.displayName as NSString).deletingPathExtension + String(localized: " (Recovered)")
        recoveryID = entry.id
        fileType = Self.writableTypes[0]
        updateChangeCount(.changeDone)
    }

    @objc func showVersionHistory(_ sender: Any?) {
        editor?.commitText()
        finishAutosave()
        guard let history = writer?.history, let window = windowForSheet else { return }
        do {
            let versions = try history.versions()
            let alert = NSAlert()
            alert.messageText = String(localized: "Version History")
            guard !versions.isEmpty else {
                alert.informativeText = String(localized: "Versions appear here as you edit this document.")
                alert.beginSheetModal(for: window)
                return
            }
            let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
            for (index, version) in versions.enumerated() {
                let title = WorkbookHistory.restoreLabel(at: index, in: versions)
                choices.menu?.addItem(withTitle: "\(version.date.formatted(date: .abbreviated, time: .standard)) · \(title)",
                                      action: nil, keyEquivalent: "")
            }
            choices.selectItem(at: min(1, versions.count - 1))
            alert.accessoryView = choices
            alert.informativeText = String(localized: "Restore a version as a new step. Later versions stay available.")
            alert.addButton(withTitle: String(localized: "Restore Version"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: window) { [weak self] response in
                let index = choices.indexOfSelectedItem
                guard let self, response == .alertFirstButtonReturn, versions.indices.contains(index) else { return }
                do {
                    let version = versions[index]
                    replaceSource(try history.loadText(version), title: String(localized: "Restore \(version.title)"))
                } catch { presentError(error) }
            }
        } catch { presentError(error) }
    }
}
