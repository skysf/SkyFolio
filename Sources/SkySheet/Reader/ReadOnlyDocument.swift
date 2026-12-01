import AppKit
import Quartz
import SkyDocs
import SkyDocumentPreview
import SkyMarkdown
import SkySheetFiles
import SkyWord

/// AppKit 管打开与窗口。文档内容、外部变更和 MCP 都从同一份已读快照取值。
class ReadOnlyDocument: NSDocument {
    struct Snapshot: Sendable {
        let bytes: Data
        let model: DocumentModel
        let markdown: MarkdownDocumentContent?
    }

    // NSDocument 默认同步读；打开以后，快照只在主线程上换。
    nonisolated(unsafe) private(set) var snapshot: Snapshot?
    private var reloadTask: Task<Void, Never>?
    private(set) var reloadedAt: Date?
    private(set) var reloadError: String?
    var reportedReload: Date?
    private(set) var markdownPreview: MarkdownPreview?
    private(set) var wordPreview: QLPreviewView?
    var readBlocks: Set<String> = [] { didSet { markdownPreview?.markRead(readBlocks) } }
    var kind: DocumentKind { .markdown }

    override class var writableTypes: [String] { [] }

    nonisolated func load(_ url: URL) throws -> Snapshot {
        let bytes = try DocumentBytes.read(url, limit: MarkdownReader.byteLimit)
        let content = try MarkdownReader.read(bytes)
        return Snapshot(bytes: bytes, model: content.model, markdown: content)
    }

    override func read(from url: URL, ofType typeName: String) throws {
        snapshot = try load(url)
    }

    override func data(ofType typeName: String) throws -> Data { throw DocumentReadError.readOnly }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(save(_:)), #selector(saveAs(_:)), #selector(saveTo(_:)), #selector(revertToSaved(_:)):
            return false
        default:
            return super.validateUserInterfaceItem(item)
        }
    }

    private var isPresented: Bool {
        !windowControllers.isEmpty || WorkspaceWindowController.shared.contains(self)
    }

    override func makeWindowControllers() {
        guard let url = fileURL, let snapshot else { return }
        let controller = NSViewController()
        if let markdown = snapshot.markdown {
            let preview = MarkdownPreview { target in
                NSDocumentController.shared.openDocument(withContentsOf: target, display: true) { _, _, error in
                    if let error { NSApp.presentError(error) }
                }
            }
            markdownPreview = preview
            controller.view = preview.view
            preview.load(markdown, from: url)
        } else if let preview = QLPreviewView(frame: .zero, style: .normal) {
            preview.autostarts = true
            preview.previewItem = url as NSURL
            wordPreview = preview
            controller.view = preview
        } else {
            controller.view = NSTextField(labelWithString: String(localized: "The system preview is unavailable."))
        }
        if WorkspaceWindowController.usesUnifiedWindow {
            WorkspaceWindowController.shared.host(self, viewController: controller)
        } else {
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 840, height: 680))
            window.minSize = NSSize(width: 340, height: 250)
            window.center()
            addWindowController(NSWindowController(window: window))
        }
    }

    override func showWindows() {
        if WorkspaceWindowController.shared.revealTab(for: self) { return }
        super.showWindows()
    }

    nonisolated override func presentedItemDidMove(to newURL: URL) {
        super.presentedItemDidMove(to: newURL)
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Finder 移动后的地址也用于 Quick Look 和 Markdown 的相对链接。
            reloadTask?.cancel()
            markdownPreview?.relocate(to: newURL)
            wordPreview?.previewItem = newURL as NSURL
            WorkspaceWindowController.shared.refreshTab(for: self)
        }
    }

    override func close() {
        reloadTask?.cancel()
        WorkspaceWindowController.shared.detach(self)
        super.close()
    }

    nonisolated override func presentedItemDidChange() {
        Task { @MainActor [weak self] in self?.scheduleReload() }
    }

    private func scheduleReload() {
        guard let url = fileURL, isPresented else { return }
        reloadTask?.cancel()
        reloadTask = Task { @MainActor [weak self] in
            do { try await self?.reload(from: url) }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self?.reloadError = error.localizedDescription } }
        }
    }

    func reload(from url: URL, backups: BackupStore = BackupStore()) async throws {
        guard let previous = snapshot else { return }
        // 文件协调、解析和备份放在后台。只有与这个窗口仍匹配的结果才替换快照。
        let job = Task.detached(priority: .utility) { [weak self] () throws -> Snapshot in
            guard let self else { throw CancellationError() }
            try Task.checkCancellation()
            var failure: NSError?
            var read: Result<Snapshot, any Error> = .failure(CocoaError(.fileReadUnknown))
            NSFileCoordinator(filePresenter: self).coordinate(readingItemAt: url, options: [], error: &failure) { file in
                read = Result { try self.load(file) }
            }
            if let failure { throw failure }
            let updated = try read.get()
            try Task.checkCancellation()
            if previous.bytes != updated.bytes { try backups.backUp(previous.bytes, of: url) }
            return updated
        }
        let updated = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard fileURL?.standardizedFileURL == url.standardizedFileURL, snapshot?.bytes == previous.bytes else { return }
        reloadError = nil
        guard previous.bytes != updated.bytes else { return }
        snapshot = updated
        reloadedAt = Date()
        readBlocks = []
        if let markdown = updated.markdown { markdownPreview?.load(markdown, from: url) }
        wordPreview?.refreshPreviewItem()
    }
}

@objc(MarkdownDocument)
final class MarkdownDocument: ReadOnlyDocument {}

@objc(WordDocument)
final class WordDocument: ReadOnlyDocument {
    override var kind: DocumentKind { .word }

    nonisolated override func load(_ url: URL) throws -> Snapshot {
        let bytes = try DocumentBytes.read(url, limit: DocxReader.byteLimit)
        return Snapshot(bytes: bytes, model: try DocxReader.read(bytes), markdown: nil)
    }
}
