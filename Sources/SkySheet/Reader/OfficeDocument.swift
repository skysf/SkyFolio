import AppKit
import SkyDocs
import SkyOfficeEditor
import SkySheetFiles
import SkyWord
import UniformTypeIdentifiers

/// 保存那一头，不管里面是哪种文档。
@MainActor
protocol OfficeSaving: AnyObject {
    var hasPendingEdits: Bool { get }
    var problem: String? { get }
    var conflict: AutosaveConflict? { get }
    var savedBytes: Data { get }
    var history: WorkbookHistory { get }
    func flush()
    func overwrite() async
    func move(to url: URL)
}

extension DocumentSaver: OfficeSaving {}

/// 能改、自动保存、存成一个包的文档（Word）在 Mac 上共用的一半：保存、另存、冲突、版本历史、外面改动、崩溃恢复。
/// 规矩和 Markdown、表格一样（设计第十节）；内容怎么读、怎么换由子类说。
class OfficeDocument: ReadOnlyDocument {
    var recoveryID = UUID()
    var recoveredFrom: URL?
    var recoveredRevision: Int?
    var recoveringRevision: Int?
    private var presentingConflict = false

    // MARK: - 子类要给的

    var saving: (any OfficeSaving)? { nil }
    /// 每改一次加一。
    var revision: Int { 0 }
    /// 还在往里打的字先交过来。没等到就返回 false：这时关掉会丢字。
    func takeInput() -> Bool { true }
    /// 上次没等到。当作还没存：退出时系统只问标着没存的文档。
    private var missesInput = false
    @discardableResult
    final func commitInput() -> Bool {
        missesInput = !takeInput()
        return !missesInput
    }
    /// 正在用输入法拼字。
    var isComposing: Bool { false }
    /// 现在的内容写成文件的字节，后台调。
    var encoder: (@Sendable () throws -> Data)? { nil }
    /// 存成一份新文件，返回写了什么。
    func writeNew(to url: URL) throws {}
    /// 从这个位置开始自动保存。
    func startSaving(at url: URL) {}
    /// 换成历史里的一版。
    func restore(_ bytes: Data, title: String) throws {}
    func saveStateChanged() { WorkspaceWindowController.shared.refreshTab(for: self) }

    // MARK: - NSDocument

    nonisolated override class var writableTypes: [String] { DocumentKind.word.contentTypes }
    override class var autosavesInPlace: Bool { false }
    override var isDocumentEdited: Bool { missesInput || saving?.hasPendingEdits ?? (fileURL == nil && encoder != nil) }
    override var reloadBaseline: Data? { saving?.savedBytes ?? snapshot?.bytes }
    override var canReload: Bool { !isDocumentEdited && !isComposing }
    /// 改没改由 `isDocumentEdited` 说了算，系统不用另记一份。
    override func updateChangeCount(_ change: NSDocument.ChangeType) {}
    override func updateChangeCount(withToken token: Any, for operation: NSDocument.SaveOperationType) {}

    override var windowForSheet: NSWindow? {
        WorkspaceWindowController.shared.contains(self) ? WorkspaceWindowController.shared.window : super.windowForSheet
    }

    /// 另存不换格式：带宏的 .docm 改名成 .docx，Word 就打不开了。
    override func writableTypes(for operation: NSDocument.SaveOperationType) -> [String] { [fileType ?? Self.writableTypes[0]] }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(save(_:)), #selector(saveAs(_:)): return encoder != nil
        case #selector(saveTo(_:)): return false
        case #selector(revertToSaved(_:)): return fileURL != nil && isDocumentEdited
        default: return super.validateUserInterfaceItem(item)
        }
    }

    override func save(withDelegate delegate: Any?, didSave selector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        commitInput()
        saving?.flush()
        let reply = DocumentReply(document: self, delegate: delegate, selector: selector, info: contextInfo)
        if fileURL == nil {
            chooseNewFile { reply.send($0) }
        } else if let conflict = saving?.conflict {
            resolve(conflict) { reply.send($0) }
        } else {
            if let problem = saving?.problem { presentError(SaveProblem(message: problem)) }
            reply.send(saving?.problem == nil && !isDocumentEdited)
        }
    }

    private struct SaveProblem: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    override func saveAs(_ sender: Any?) {
        commitInput()
        chooseNewFile { _ in }
    }

    override func save(to url: URL, ofType typeName: String, for operation: NSDocument.SaveOperationType, completionHandler: @escaping (Error?) -> Void) {
        commitInput()
        saving?.flush()
        if operation == .saveOperation, fileURL?.standardizedFileURL == url.standardizedFileURL {
            return completionHandler(saving?.problem.map { SaveProblem(message: $0) })
        }
        guard operation == .saveAsOperation, encoder != nil else { return completionHandler(CocoaError(.userCancelled)) }
        do {
            try writeNew(to: url)
            fileURL = url
            fileType = typeName
            recoveredFrom = nil
            startSaving(at: url)
            RecoveryCoordinator.shared.forget(self)
            WorkspaceController.shared.recordOpen(url)
            saveStateChanged()
            completionHandler(nil)
        } catch { completionHandler(error) }
    }

    private func chooseNewFile(completion: @escaping (Bool) -> Void) {
        guard let window = windowForSheet else { return completion(false) }
        let type = fileType ?? Self.writableTypes[0]
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(type)].compactMap { $0 }
        panel.directoryURL = (fileURL ?? recoveredFrom)?.deletingLastPathComponent()
        panel.nameFieldStringValue = (displayName as NSString).deletingPathExtension
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return completion(false) }
            self.save(to: url, ofType: type, for: .saveAsOperation) { error in
                if let error { self.presentError(error) }
                completion(error == nil)
            }
        }
    }

    private func resolve(_ conflict: AutosaveConflict, completion: @escaping (Bool) -> Void) {
        guard !presentingConflict, let window = windowForSheet else { return completion(false) }
        presentingConflict = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        let name = displayName ?? String(localized: "Untitled")
        alert.messageText = conflict.mayOverwrite ? String(localized: "Another app changed “\(name)”.") : conflict.localizedDescription
        alert.informativeText = String(localized: "Save As keeps both files. Overwrite backs up the other version first. Reload shows the version on disk.")
        for title in [String(localized: "Save As…"), String(localized: "Overwrite"), String(localized: "Reload"), String(localized: "Cancel")] { alert.addButton(withTitle: title) }
        alert.buttons[1].isEnabled = conflict.mayOverwrite
        alert.beginSheetModal(for: window) { answer in
            self.presentingConflict = false
            switch answer {
            case .alertFirstButtonReturn: self.chooseNewFile(completion: completion)
            case .alertSecondButtonReturn:
                Task { @MainActor in
                    await self.saving?.overwrite()
                    if let problem = self.saving?.problem { self.presentError(SaveProblem(message: problem)) }
                    completion(self.saving?.problem == nil)
                }
            case .alertThirdButtonReturn:
                do { try self.reloadDiscardingEdits() } catch { self.presentError(error) }
                completion(self.saving?.problem == nil)
            default: completion(false)
            }
        }
    }

    /// 保存有问题时提示条上的按钮。
    func resolveSaveIssue() {
        guard let conflict = saving?.conflict else { return save(nil) }
        resolve(conflict) { _ in }
    }

    // MARK: - 外面改过、挪了

    func reloadDiscardingEdits() throws {
        guard let url = fileURL else { return }
        saving?.flush()
        let fresh = try load(url)
        if let previous = reloadBaseline, previous != fresh.bytes { try BackupStore().backUp(previous, of: url) }
        snapshot = fresh
        reloadedAt = Date()
        didReload(fresh, from: url)
    }

    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        try MainActor.assumeIsolated { try reloadDiscardingEdits() }
    }

    override func didRelocate(to url: URL) { saving?.move(to: url) }

    // MARK: - 关闭

    override func canClose(withDelegate delegate: Any, shouldClose selector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        guard commitInput() else {
            presentError(SaveProblem(message: String(localized: "Your last edit is still being processed. Wait a moment, then close the document again.")))
            return DocumentReply(document: self, delegate: delegate, selector: selector, info: contextInfo).send(false)
        }
        saving?.flush()
        super.canClose(withDelegate: delegate, shouldClose: selector, contextInfo: contextInfo)
    }

    override func close() {
        saving?.flush()
        RecoveryCoordinator.shared.forget(self)
        super.close()
    }

    // MARK: - 版本历史

    @objc func showVersionHistory(_ sender: Any?) {
        commitInput()
        saving?.flush()
        guard let history = saving?.history, let window = windowForSheet else { return }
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
                choices.menu?.addItem(withTitle: "\(version.date.formatted(date: .abbreviated, time: .standard)) · \(title)", action: nil, keyEquivalent: "")
            }
            choices.selectItem(at: min(1, versions.count - 1))
            alert.accessoryView = choices
            alert.informativeText = String(localized: "Restore a version as a new step. Later versions stay available.")
            alert.addButton(withTitle: String(localized: "Restore Version"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: window) { [weak self] response in
                let index = choices.indexOfSelectedItem
                guard let self, response == .alertFirstButtonReturn, versions.indices.contains(index) else { return }
                do { try restore(history.loadPackage(versions[index]), title: String(localized: "Restore \(versions[index].title)")) }
                catch { presentError(error) }
            }
        } catch { presentError(error) }
    }
}

/// NSDocument 老式的「办完了告诉我」回调。
struct DocumentReply {
    let document: NSDocument
    let delegate: Any?
    let selector: Selector?
    let info: UnsafeMutableRawPointer?

    func send(_ value: Bool) {
        guard let delegate = delegate as? NSObject, let selector, delegate.responds(to: selector) else { return }
        typealias Callback = @convention(c) (NSObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?) -> Void
        unsafeBitCast(delegate.method(for: selector), to: Callback.self)(delegate, selector, document, value, info)
    }
}
