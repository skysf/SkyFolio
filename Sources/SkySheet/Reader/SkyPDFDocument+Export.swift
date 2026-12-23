import AppKit
import SkyDocs
import SkyPDF
import SkyPDFEditor
import UniformTypeIdentifiers

// 导出：先选页码，再选存在哪里。原 PDF 永远不写。

extension SkyPDFDocument {
    /// File 菜单、⌘E 和工具栏的导出按钮。
    @objc func exportPDF(_ sender: Any?) {
        guard let tab, !tab.isBusy, tab.exportRequest == nil else { return }
        finishDraft()
        tab.exportResult = nil
        tab.exportRequest = makeExportRequest()
    }

    private func makeExportRequest(afterChange: Bool = false) -> PDFExportRequest? {
        guard let session, let bytes = snapshot?.bytes else { return nil }
        return PDFExportRequest(session: session, source: bytes, afterChange: afterChange)
    }

    /// 选到一半原文件变了：刚才的提示和页码说的是旧的那份，请用户重新看一遍。
    private func restartExport() { tab?.exportRequest = makeExportRequest(afterChange: true) }

    /// 页码选好了，问存到哪里。
    func chooseExportDestination(_ request: PDFExportRequest, pages: [Int]?) {
        guard let tab, let window = windowForSheet, let source = fileURL else { return }
        guard request.isCurrent(in: tab.session) else { return restartExport() }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.directoryURL = source.deletingLastPathComponent()
        panel.nameFieldStringValue = Self.exportName(for: source)
        let guardian = ExportPanelGuard(source: { [weak self] in self?.fileURL ?? source }, bytes: request.source)
        panel.delegate = guardian
        panel.beginSheetModal(for: window) { [weak self] answer in
            withExtendedLifetime(guardian) {}
            guard answer == .OK, let url = panel.url else { return }
            // 用户同意的是此刻看到的情形：那里有没有文件、是哪个文件，现在就记下来。
            let target = PDFExportTarget(url)
            Task { await self?.export(request, pages: pages, to: target) }
        }
    }

    static func exportName(for source: URL) -> String {
        String(localized: "\(source.deletingPathExtension().lastPathComponent) (Annotated).pdf")
    }

    /// 画、核对、写都在后台。成了说存在哪里，没成说原因，两种都留在这份文档的窗口里。
    @discardableResult
    func export(_ request: PDFExportRequest, pages: [Int]?, to target: PDFExportTarget) async -> Bool {
        guard let tab, !tab.isBusy else { return false }
        guard request.isCurrent(in: tab.session) else { restartExport(); return false }
        tab.working = String(localized: "Preparing the PDF…")
        tab.exportResult = nil
        let drawn = await Task.detached(priority: .userInitiated) { Result { try request.export(pages: pages) } }.value
        // 画的时候原文件变了：画好的是旧的那份，不写，请用户重新确认。
        guard request.isCurrent(in: tab.session), let source = fileURL else {
            tab.working = nil
            restartExport()
            return false
        }
        let stamp = snapshot?.pdf?.stamp
        let written = await Task.detached(priority: .userInitiated) {
            Result { try target.write(drawn.get(), source: source, bytes: request.source, stamp: stamp) }
        }.value
        tab.working = nil
        tab.exportResult = written.map { target.url }.mapError { PDFExportFailure(reason: $0.localizedDescription) }
        return (try? written.get()) != nil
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

    /// 云盘上的照片可能要先下载，读文件放在后台。
    func addImage(from url: URL) { Task { await loadImage(from: url) } }

    func loadImage(from url: URL) async {
        guard let tab, !tab.isBusy else { return }
        tab.working = String(localized: "Adding the image…")
        let loaded = await Task.detached(priority: .userInitiated) {
            Result { () throws -> Data in
                do { return try DocumentBytes.read(url, limit: PDFEditSession.imageByteLimit) }
                catch DocumentReadError.tooLarge { throw PDFEditError.imageTooLarge }
            }
        }.value
        tab.working = nil
        do { try tab.session.addImage(loaded.get()) } catch { tab.problem = error.localizedDescription }
    }
}

/// 在保存面板里就拦下原文件，不等导出完了才说不行。真正写之前 PDFExporter.write 还会再核对一次。
private final class ExportPanelGuard: NSObject, NSOpenSavePanelDelegate {
    /// 面板开着时原文件可能改名，每次都问现在的。
    private let source: @MainActor () -> URL
    private let bytes: Data
    init(source: @escaping @MainActor () -> URL, bytes: Data) {
        self.source = source
        self.bytes = bytes
    }

    func panel(_ sender: Any, validate url: URL) throws {
        guard !PDFExporter.isSource(url, source: MainActor.assumeIsolated { source() }, bytes: bytes) else { throw PDFExportError.wouldReplaceSource }
    }
}
