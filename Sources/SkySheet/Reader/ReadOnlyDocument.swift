import AppKit
import SkyDocs
import SkyDocumentPreview
import SkyMarkdown
import SkySheetFiles

/// AppKit 管打开与窗口。文档内容、外部变更和 MCP 都从同一份已读快照取值。
class ReadOnlyDocument: NSDocument {
    struct Snapshot: Sendable {
        let bytes: Data
        let markdown: MarkdownDocumentContent
        var model: DocumentModel { markdown.model }
    }

    // NSDocument 默认同步读；打开以后，快照只在主线程上换。
    nonisolated(unsafe) private(set) var snapshot: Snapshot?
    private(set) var reloadedAt: Date?
    private(set) var reloadError: String?
    var reportedReload: Date?
    private(set) var markdownPreview: MarkdownPreview?
    var readBlocks: Set<String> = [] { didSet { markdownPreview?.markRead(readBlocks) } }
    var kind: DocumentKind { .markdown }

    override class var writableTypes: [String] { [] }

    nonisolated func load(_ url: URL) throws -> Snapshot {
        let bytes = try DocumentBytes.read(url, limit: MarkdownReader.byteLimit)
        return Snapshot(bytes: bytes, markdown: try MarkdownReader.read(bytes))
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

    override func makeWindowControllers() {
        guard let url = fileURL, let snapshot else { return }
        let controller = NSViewController()
        let preview = MarkdownPreview { target in
            NSDocumentController.shared.openDocument(withContentsOf: target, display: true) { _, _, error in
                if let error { NSApp.presentError(error) }
            }
        }
        markdownPreview = preview
        controller.view = preview.view
        preview.load(snapshot.markdown, from: url)
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 840, height: 680))
        window.minSize = NSSize(width: 340, height: 250)
        window.center()
        addWindowController(NSWindowController(window: window))
    }

    nonisolated override func presentedItemDidChange() {
        Task { @MainActor [weak self] in
            guard let self, let url = fileURL, !windowControllers.isEmpty else { return }
            do { try reload(from: url) }
            catch { reloadError = error.localizedDescription }
        }
    }

    func reload(from url: URL, backups: BackupStore = BackupStore()) throws {
        guard let previous = snapshot else { return }
        let updated = try load(url)
        guard previous.bytes != updated.bytes else { return }
        try backups.backUp(previous.bytes, of: url)
        snapshot = updated
        reloadedAt = Date()
        reloadError = nil
        readBlocks = []
        markdownPreview?.load(updated.markdown, from: url)
    }
}

@objc(MarkdownDocument)
final class MarkdownDocument: ReadOnlyDocument {}
