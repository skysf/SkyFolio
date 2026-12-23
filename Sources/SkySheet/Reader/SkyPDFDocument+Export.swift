import AppKit
import SkyPDF
import SkyPDFEditor
import UniformTypeIdentifiers

// 导出：先选页码，再选存在哪里。原 PDF 永远不写。

extension SkyPDFDocument {
    /// File 菜单、⌘E 和工具栏的导出按钮。
    @objc func exportPDF(_ sender: Any?) {
        guard let tab, let bytes = snapshot?.bytes, !tab.isBusy else { return }
        finishDraft()
        tab.exportOptions = PDFExportOptions(source: bytes, markups: tab.session.markups)
    }

    /// 页码选好了，问存到哪里。
    func chooseExportDestination(pages: [Int]?) {
        guard let window = windowForSheet, let source = fileURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.directoryURL = source.deletingLastPathComponent()
        panel.nameFieldStringValue = Self.exportName(for: source)
        let guardian = ExportPanelGuard(source: source)
        panel.delegate = guardian
        panel.beginSheetModal(for: window) { [weak self] answer in
            withExtendedLifetime(guardian) {}
            guard answer == .OK, let target = panel.url else { return }
            Task { await self?.export(pages: pages, to: target) }
        }
    }

    static func exportName(for source: URL) -> String {
        String(localized: "\(source.deletingPathExtension().lastPathComponent) (Annotated).pdf")
    }

    /// 画、核对、写都在后台。成了说存在哪里，没成说原因，两种都留在这份文档的窗口里。
    @discardableResult
    func export(pages: [Int]?, to target: URL) async -> Bool {
        guard let tab, let bytes = snapshot?.bytes, let source = fileURL, !tab.isBusy else { return false }
        finishDraft()
        let markups = tab.session.markups
        tab.isBusy = true
        tab.exportResult = nil
        let result = await Task.detached(priority: .userInitiated) {
            Result {
                let exported = try PDFExporter.export(bytes, markups: markups, pages: pages)
                try PDFExporter.write(exported, to: target, source: source)
            }
        }.value
        tab.isBusy = false
        tab.exportResult = result.map { target }.mapError { PDFExportFailure(reason: $0.localizedDescription) }
        return (try? result.get()) != nil
    }

    func chooseImage() {
        guard let window = windowForSheet, let session else { return }
        session.finishEditing()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .gif, .bmp, .webP]
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Add Image")
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK, let url = panel.url else { return }
            self?.addImage(from: url)
        }
    }

    func addImage(from url: URL) {
        guard let session else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= PDFEditSession.imageByteLimit else { throw PDFEditError.imageTooLarge }
            try session.addImage(Data(contentsOf: url))
        } catch {
            tab?.problem = error.localizedDescription
        }
    }
}

/// 在保存面板里就拦下原文件，不等导出完了才说不行。真正写之前 PDFExporter.write 还会再核对一次。
private final class ExportPanelGuard: NSObject, NSOpenSavePanelDelegate {
    private let source: URL
    init(source: URL) { self.source = source }

    func panel(_ sender: Any, validate url: URL) throws {
        guard !PDFExporter.isSource(url, source: source) else { throw PDFExportError.wouldReplaceSource }
    }
}
