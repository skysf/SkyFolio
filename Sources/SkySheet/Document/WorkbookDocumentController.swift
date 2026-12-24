import AppKit
import SkyDocs
import SkyPDF

/// 退出整个 App 时，NSDocumentController 先问 `hasEditedDocuments`，再只对标脏的文档调 canClose。
/// 编辑框里只有待提交的字时文档还是干净的：不先提交就会不问一声就退出，字丢掉。
/// 2026-11-16 在本机跑过：⌘Q 走 terminate: → _shouldTerminate → 私有的 closeAll → hasEditedDocuments；
/// Dock 的「退出」、注销关机走 Apple 事件，在调 terminate: 之前就经 _shouldTerminate 问过它，
/// 公开的 reviewUnsavedDocuments 两条路都不经过。所以只能在这里先提交，并同步结束撤销分组（和关窗口的 canClose 同一个理由）。
/// 要成为 NSDocumentController.shared，得在任何地方碰 shared 之前建好（AppDelegate.applicationWillFinishLaunching）。
final class WorkbookDocumentController: NSDocumentController {
    override func typeForContents(of url: URL) throws -> String {
        if let kind = DocumentKind(url: url), !kind.isWorkbook {
            return kind.contentType(for: url.pathExtension) ?? kind.contentTypes[0]
        }
        return try super.typeForContents(of: url)
    }

    override func documentClass(forType typeName: String) -> AnyClass? {
        if DocumentKind.markdown.contentTypes.contains(typeName) { return MarkdownDocument.self }
        if DocumentKind.word.contentTypes.contains(typeName) { return WordDocument.self }
        if DocumentKind.slides.contentTypes.contains(typeName) { return SlideDocument.self }
        if DocumentKind.pdf.contentTypes.contains(typeName) { return SkyPDFDocument.self }
        if let registered = super.documentClass(forType: typeName) { return registered }
        // 后台自检的可执行程序没有 App 包，打开工作簿仍走同一个文档控制器。
        if [DocumentKind.xlsx, .csv].contains(where: { $0.contentTypes.contains(typeName) }) { return WorkbookDocument.self }
        return nil
    }

    typealias OpenReply = (NSDocument?, Bool, (any Error)?) -> Void
    /// 正在后台读的 PDF，和等着它的人。
    private var openingPDFs: [URL: [OpenReply]] = [:]

    /// PDF 先在后台读好、解析好，再照常打开，几百 MB 的文件也不卡界面。
    /// 不用系统的「并发打开」（canConcurrentlyReadDocuments）：那样整个文档对象在后台线程上建，
    /// 我们重写的方法都归主线程，一碰就崩（2026-12-24 自检抓到）。
    /// 同一个文件只会有一个文档：读的时候又来打开一次，等同一个结果；两份会话各存各的，会互相盖掉草稿。
    override func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping OpenReply) {
        guard DocumentKind(url: url) == .pdf else {
            return super.openDocument(withContentsOf: url, display: display, completionHandler: completionHandler)
        }
        // 从软链接、别的大小写写法进来的，也认到同一个文件上。
        let file = (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath).map { URL(fileURLWithPath: $0) }
            ?? url.standardizedFileURL.resolvingSymlinksInPath()
        let open = documents.first { $0.fileURL.map { PDFExporter.isSource($0, source: file) } ?? false }
        guard open == nil else {
            return super.openDocument(withContentsOf: open?.fileURL ?? file, display: display, completionHandler: completionHandler)
        }
        guard openingPDFs[file] == nil else {
            openingPDFs[file]?.append(completionHandler)
            return
        }
        openingPDFs[file] = [completionHandler]
        Task {
            // 读不了的把原因带过去，由下面照常报错；不能再到主线程上重读一遍，损坏的大文件、没下载完的云盘文件会卡很久。
            let prepared = await Task.detached(priority: .userInitiated) { Result { try SkyPDFDocument.Prepared(file) } }.value
            SkyPDFDocument.prepared[file.standardizedFileURL] = prepared
            super.openDocument(withContentsOf: file, display: display) { document, already, error in
                SkyPDFDocument.prepared[file.standardizedFileURL] = nil
                let waiting = self.openingPDFs.removeValue(forKey: file) ?? []
                for (index, reply) in waiting.enumerated() { reply(document, already || index > 0, error) }
            }
        }
    }

    override var hasEditedDocuments: Bool {
        for case let document as WorkbookDocument in documents {
            document.session?.commitEditing(groupUndo: true)
            document.finishAutosave()
        }
        for case let document as MarkdownDocument in documents {
            document.editor?.commitText()
            document.finishAutosave()
        }
        for case let document as OfficeDocument in documents {
            document.commitInput()
            document.saving?.flush()
        }
        for case let document as SkyPDFDocument in documents { document.finishDraft() }
        return super.hasEditedDocuments
    }
}
