import AppKit
import SkySheetCore
import SkySheetFiles

extension WorkbookDocument {
    func attachAutosave(url: URL, loaded: LoadedWorkbook, history: WorkbookHistory? = nil, backups: BackupStore = BackupStore()) {
        autosaveWriter = WorkbookAutosave(url: url, loaded: loaded, history: history ?? WorkbookHistory(file: url), backups: backups, presenter: self)
        latestEdit = nil
        autosavedRevision = nil
        lastSaveIssue = nil
        // 窗口里现在就是文件里的内容。存不了以后选了重新载入，底栏也不能还写着没存成。
        session?.saveState = settled(.unchanged)
    }

    /// 文件里就是现在这样的时候该显示什么。打开的是 csv / tsv、窗口里不止一张表（AI 加的，或者重开时从历史找回的），
    /// 文件里就不全，不能只说存好了。
    func settled(_ state: WorkbookSaveState) -> WorkbookSaveState {
        guard csvFormat != nil, let session, session.workbook.sheets.count > 1 else { return state }
        return .savedOneSheet
    }

    func saveStep(_ title: String, aiRound: UUID? = nil) {
        guard let session else { return }
        guard let url = fileURL, var writer = autosaveWriter else {
            session.saveState = .unsaved
            return
        }
        if url.standardizedFileURL != writer.url.standardizedFileURL {
            finishAutosave()
            writer = WorkbookAutosave(url: url, bytes: writer.lastFileBytes, format: csvFormat,
                                      history: WorkbookHistory(file: url), presenter: self)
            autosaveWriter = writer
        }
        let change = WorkbookAutosave.Change(title, workbook: session.workbook, source: source, baseline: baseline,
                                             aiRound: aiRound)
        latestEdit = change.id
        session.saveState = .saving
        writer.submit(change) { [weak self] receipt in self?.accept(receipt) }
    }

    func finishAutosave() {
        guard latestEdit != nil, let receipt = autosaveWriter?.flush() else { return }
        accept(receipt)
    }

    private func accept(_ receipt: WorkbookAutosave.Receipt) {
        guard latestEdit == receipt.id else { return }
        lastSaveIssue = receipt.error
        if let error = receipt.error {
            session?.saveState = .failed(error.localizedDescription)
            if !isDocumentEdited { updateChangeCount(.changeDone) }
        } else {
            fileModificationDate = receipt.modificationDate ?? fileModificationDate
            session?.saveState = settled(.saved)
            backedUp = true
            latestEdit = nil
            updateChangeCount(.changeCleared)
            autosavedRevision = session?.revision
            RecoveryCoordinator.shared.forget(self)
        }
        WorkspaceWindowController.shared.refreshTab(for: self)
    }

    /// AI 用 save_copy replace=true 存回本文件：等于替用户按 ⌘S，不弹窗（作者 2026-11-25：AI 改完直接存，靠历史退回）。
    /// 等后台写完，还有没进文件的改动就再写一次。写不回去（比如文件被别的程序改过）就抛出原因：文件不动，改动在历史里。
    func writeBackNow() throws {
        guard autosaveWriter != nil else { throw CocoaError(.fileWriteUnknown) }
        finishAutosave()
        if lastSaveIssue == nil, isDocumentEdited {
            saveStep(String(localized: "Save"), aiRound: AISession.shared.roundID)
            finishAutosave()
        }
        if let lastSaveIssue { throw lastSaveIssue }
    }

    @objc func showVersionHistory(_ sender: Any?) {
        session?.commitEditing(groupUndo: true)
        finishAutosave()
        guard let history = autosaveWriter?.history, let window = windowForSheet else { return }
        do {
            let versions = try history.versions()
            let panel = NSAlert()
            panel.messageText = String(localized: "Version History")
            guard !versions.isEmpty else {
                panel.informativeText = String(localized: "Versions appear here as you edit this workbook.")
                panel.beginSheetModal(for: window)
                return
            }
            let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
            for (index, version) in versions.enumerated() {
                let title = WorkbookHistory.restoreLabel(at: index, in: versions)
                choices.menu?.addItem(withTitle: "\(version.date.formatted(date: .abbreviated, time: .standard))  ·  \(title)",
                                      action: nil, keyEquivalent: "")
            }
            choices.selectItem(at: min(1, versions.count - 1))
            panel.accessoryView = choices
            panel.informativeText = String(localized: "Restore a version as a new step. Later versions stay available.")
            panel.addButton(withTitle: String(localized: "Restore Version"))
            panel.addButton(withTitle: String(localized: "Cancel"))
            panel.beginSheetModal(for: window) { [weak self] answer in
                guard answer == .alertFirstButtonReturn, versions.indices.contains(choices.indexOfSelectedItem) else { return }
                do { try self?.restoreVersion(versions[choices.indexOfSelectedItem]) }
                catch { self?.presentError(error) }
            }
        } catch { presentError(error) }
    }

    func restoreVersion(_ version: WorkbookHistory.Version) throws {
        guard let session, let writer = autosaveWriter else { return }
        finishAutosave()
        let loaded = try writer.history.load(version)
        guard loaded.workbook.sheets.contains(where: { $0.visibility == .visible }) else { throw CocoaError(.fileReadCorruptFile) }
        session.editing = nil
        source = loaded.source
        baseline = loaded.workbook
        session.replaceWorkbook(loaded.workbook)
        session.resetSelection()
        undoManager?.removeAllActions()
        updateChangeCount(.changeDone)
        saveStep(String(localized: "Restore \(version.title)"))
    }
}
