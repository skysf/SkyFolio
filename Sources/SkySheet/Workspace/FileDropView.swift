import AppKit
import SkyDocs

/// 工作区窗口的底层视图：从访达拖进来的文件，能打开的就打开成标签。
/// 自己收拖放的视图（比如 Markdown 原文）照旧先收，落不到这里。
final class FileDropView: NSView {
    /// 自检里换掉。
    var open: ([URL]) -> Void = { urls in urls.forEach { WorkspaceController.shared.openFile(url: $0) } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { DocumentKind(url: $0) != nil }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.files(on: sender.draggingPasteboard).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = Self.files(on: sender.draggingPasteboard)
        guard !files.isEmpty else { return false }
        open(files)
        return true
    }
}
