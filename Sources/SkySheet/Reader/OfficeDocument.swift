import AppKit
import SkyDocs
import SkyDocumentPreview
import SkyOfficeEditor
import SkySheetFiles
import SkySlides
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

/// Word 和 PPT。两种文件的规矩完全一样，差别都在 `OfficeContent` 里；分成两个类只因为系统按类找文件类型。
@objc(WordDocument)
final class WordDocument: OfficeDocument {
    override class var file: any OfficeFile.Type { WordFile.self }
}

@objc(SlideDocument)
final class SlideDocument: OfficeDocument {
    override class var file: any OfficeFile.Type { SlideFile.self }
}

/// 能改、自动保存、存成一个包的文档在 Mac 上的样子：打开、保存、另存、冲突、版本历史、外面改动、崩溃恢复。
/// 规矩和 Markdown、表格一样（设计第十节）；内容的事都在 `content` 里。
class OfficeDocument: ReadOnlyDocument {
    nonisolated class var file: any OfficeFile.Type { WordFile.self }

    var recoveryID = UUID()
    var recoveredFrom: URL?
    var recoveredRevision: Int?
    var recoveringRevision: Int?
    private var presentingConflict = false
    private(set) var tab: OfficeTabModel?
    var content: (any AnyOfficeContent)? { tab?.content }
    var saving: (any OfficeSaving)? { content?.saving }

    override var kind: DocumentKind { Self.file.kind }
    /// 每改一次加一。
    var revision: Int { content?.revision ?? 0 }
    var isComposing: Bool { content?.isComposing ?? false }
    /// 现在的内容写成文件的字节，后台调。
    var encoder: (@Sendable () throws -> Data)? {
        if let content { return content.encode }
        guard let file = snapshot?.office else { return nil }
        return { @Sendable in try file.encoded() }
    }

    nonisolated override func load(_ url: URL) throws -> Snapshot {
        let type = Self.file
        return try Self.snapshot(of: DocumentBytes.read(url, limit: type.byteLimit))
    }

    nonisolated private static func snapshot(of bytes: Data) throws -> Snapshot {
        func open<File: OfficeFile>(_ type: File.Type) throws -> Snapshot {
            let (file, model) = try type.opened(bytes)
            return Snapshot(bytes: bytes, model: model, markdown: nil, office: file)
        }
        return try open(Self.file)
    }

    override func makeWindowControllers() {
        guard let tab = makeTab() else { return }
        if let fileURL { startSaving(at: fileURL) }
        host(OfficeViewController(tab: tab))
    }

    /// 建编辑器。整窗截图也走这里，只是不接自动保存。
    func makeTab() -> OfficeTabModel? {
        guard tab == nil, let file = snapshot?.office else { return tab }
        func make(_ file: some OfficeFile) -> any AnyOfficeContent { OfficeContent(file, openLink: { Self.open($0) }) }
        let content = make(file)
        content.document = self
        let tab = OfficeTabModel(document: self, content: content)
        // 恢复出来的、刚新建的，直接能写。
        if fileURL == nil || content.isBlank { tab.mode = .edit }
        self.tab = tab
        undoManager = content.page.view.undoManager
        return tab
    }

    private static func open(_ link: String) {
        guard let url = URL(string: link), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
        NSWorkspace.shared.open(url)
    }

    /// 从这个位置开始自动保存。
    func startSaving(at url: URL) {
        let isOwn = url == fileURL && saving == nil
        content?.startSaving(at: url, bytes: (isOwn ? snapshot?.bytes : nil) ?? (try? Data(contentsOf: url)) ?? Data())
        saveStateChanged()
    }

    func saveStateChanged() {
        tab?.saveProblem = saving?.problem
        if saving?.hasPendingEdits == false {
            RecoveryCoordinator.shared.forget(self)
            tab?.previewIsStale = true
        }
        WorkspaceWindowController.shared.refreshTab(for: self)
    }

    /// 上次没等到网页里最后敲的字。当作还没存：退出时系统只问标着没存的文档。
    private var missesInput = false

    /// 输入法里还没定的字先定下来，再等网页把敲过的都交过来。没等到就返回 false：这时关掉会丢字。
    @discardableResult
    func commitInput() -> Bool {
        guard let content else { return true }
        if content.isComposing { (content.page.view as Any as? NSTextInputClient)?.unmarkText() }
        missesInput = !content.page.settle()
        return !missesInput
    }

    // MARK: - NSDocument

    nonisolated override class var writableTypes: [String] { file.kind.contentTypes }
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

    private func writeNew(to url: URL) throws {
        if let content { return try content.writeNew(to: url) }
        guard let encoder else { throw CocoaError(.fileWriteUnknown) }
        try NewFile.write(encoder(), to: url)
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

    override func didReload(_ snapshot: Snapshot, from url: URL) {
        guard let file = snapshot.office else { return }
        tab?.banner = nil
        content?.reload(file, bytes: snapshot.bytes, at: url)
        saveStateChanged()
        tab?.previewIsStale = true
        RecoveryCoordinator.shared.forget(self)
        WorkspaceWindowController.shared.refreshTab(for: self)
    }

    override func didRelocate(to url: URL) {
        saving?.move(to: url)
        tab?.previewIsStale = true
    }

    /// 从恢复副本读出来的，变成「（Recovered）」的未命名文档。
    func adoptRecovery(_ bytes: Data, entry: RecoveryStore.Entry) throws {
        snapshot = try Self.snapshot(of: bytes)
        recoveredFrom = entry.originalPath.map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(entry.displayName)
        displayName = (entry.displayName as NSString).deletingPathExtension + String(localized: " (Recovered)")
        recoveryID = entry.id
        fileType = kind.contentType(for: entry.package ?? "") ?? kind.contentTypes[0]
    }

    // MARK: - AI

    override func paintReadBlocks() { content?.markRead(readBlocks) }

    /// 跳到 AI 说的那一块。系统预览里指不到某一段，换到编辑那一页。
    func show(_ block: String) {
        if content?.show(block) == true { tab?.mode = .edit }
    }

    /// 用户正看着哪里、选中了什么。系统预览问不出来。
    func position() async -> MarkdownPreview.Position? { tab?.mode == .edit ? await content?.position() : nil }

    func undoAIFromBanner() {
        do { try content?.undoRound() } catch { tab?.canUndoRound = false }
    }

    // MARK: - 插图

    func chooseImage() {
        guard let window = windowForSheet, let content else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return }
            guard let data = EditorPicture.data(contentsOf: url) else { self.presentError(EditError.unsupportedImage); return }
            content.insertPicture(data)
        }
    }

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
                do { try content?.restore(history.loadPackage(versions[index]), title: String(localized: "Restore \(versions[index].title)")) }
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
