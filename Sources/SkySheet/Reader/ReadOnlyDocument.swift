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
