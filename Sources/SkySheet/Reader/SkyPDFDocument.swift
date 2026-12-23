import AppKit
import PDFKit
import SkyDocs
import SkyPDF
import SkyPDFEditor
import SkySheetFiles

/// 打开的 PDF。原文件只读：标注记在本机草稿里，导出时才画进另一份新文件（docs/plans/2026-12-23-pdf.md）。
/// 名字带 Sky 是为了和 PDFKit 的 PDFDocument 分开。
@objc(SkyPDFDocument)
final class SkyPDFDocument: ReadOnlyDocument {
    private var loadedDraft: Result<PDFDraftStore.Draft?, any Error> = .success(nil)
    private(set) var tab: PDFTabModel?
    var session: PDFEditSession? { tab?.session }
    private var writer: PDFDraftWriter?
    /// 草稿存不下去的原因。不能悄悄过去：用户以为存着，其实没有。
    private(set) var draftError: (any Error)? { didSet { tab?.draftError = draftError?.localizedDescription } }
    var textState = PDFTextState.idle
    /// 外面改了文件，还没换上：用户正在打字或拖动时先等着，做完再换。
    private var missedReload = false
    /// 关窗口时和标签页核对：等待期间又改过的要重新检查。
    private(set) var revision = 0

    /// 自检里换掉，不弹窗。
    static var confirmDiscard: @MainActor (SkyPDFDocument, any Error, @escaping (Bool) -> Void) -> Void = { document, error, answer in
        document.presentDiscardAlert(error, answer: answer)
    }

    override var kind: DocumentKind { .pdf }

    nonisolated static var draftStore: PDFDraftStore {
        PDFDraftStore(root: SafetyFolders.applicationSupport.appendingPathComponent("PDF Drafts", isDirectory: true))
    }

    nonisolated override func load(_ url: URL) throws -> Snapshot { try Self.parse(url) }

    private nonisolated static func parse(_ url: URL) throws -> Snapshot {
        let bytes = try DocumentBytes.read(url, limit: PDFSource.byteLimit)
        return Snapshot(bytes: bytes, model: DocumentModel(blocks: []), markdown: nil,
                        pdf: ParsedPDF(document: try PDFEditSession.prepare(bytes)))
    }

    override func read(from url: URL, ofType typeName: String) throws {
        // NSDocument 在主线程上同步读。平常 WorkbookDocumentController 已经在后台读好了；
        // 没有准备好的，或者准备好以后文件又变了，才在这里现读。
        try MainActor.assumeIsolated {
            let ready = Self.prepared.removeValue(forKey: url.standardizedFileURL)
            let current = ready.flatMap { $0.stamp == Prepared.stamp(of: url) ? $0 : nil }
            let opened: Prepared
            do { opened = try current ?? Prepared(url) } catch {
                // 系统报的是「某某文件打不开」，只会接上 failureReason；不给的话用户不知道是因为有密码。
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                              userInfo: [NSLocalizedFailureReasonErrorKey: error.localizedDescription, NSUnderlyingErrorKey: error])
            }
            loadedDraft = opened.draft
            snapshot = opened.snapshot
        }
    }

    /// 读一份 PDF 的全部重活：读字节、解析、算哈希找草稿。大文件、交叉引用表坏掉的文件要好几秒。
    struct Prepared: Sendable {
        fileprivate let stamp: Stamp?
        fileprivate let snapshot: Snapshot
        fileprivate let draft: Result<PDFDraftStore.Draft?, any Error>

        struct Stamp: Equatable, Sendable { let date: Date?, size: Int? }

        fileprivate static func stamp(of url: URL) -> Stamp? {
            // 新建一个 URL：URL 会记住以前查过的结果。
            let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return values.map { Stamp(date: $0.contentModificationDate, size: $0.fileSize) }
        }

        nonisolated init(_ url: URL) throws {
            stamp = Self.stamp(of: url)
            let snapshot = try SkyPDFDocument.parse(url)
            self.snapshot = snapshot
            draft = Result { try SkyPDFDocument.draftStore.load(for: url, source: snapshot.bytes) }
        }
    }

    /// 后台读好、等着马上被 read(from:ofType:) 取走的。
    static var prepared: [URL: Prepared] = [:]

    override func makeWindowControllers() {
        guard prepareSession(savingDrafts: true), let tab else { return }
        host(PDFViewController(tab: tab))
    }

    /// 建编辑会话。整窗截图也走这里，只是不存草稿。
    func prepareSession(savingDrafts: Bool) -> Bool {
        guard tab == nil, let url = fileURL, let snapshot, let parsed = snapshot.pdf else { return false }
        var markups: [PDFMarkup] = []
        var changed = false
        var problem: String?
        switch loadedDraft {
        case .success(let draft):
            markups = draft?.markups ?? []
            changed = draft?.sourceChanged ?? false
        case .failure(let error):
            // 草稿库会把读不懂的那份挪到一边，不盖掉也不删，新加的照常存。
            problem = String(localized: "\(error.localizedDescription) Anything you add now is saved separately.")
        }
        undoManager?.levelsOfUndo = 100
        let tab = PDFTabModel(document: self, session: makeSession(parsed, markups: markups))
        tab.sourceChanged = changed && !markups.isEmpty
        tab.problem = problem
        self.tab = tab
        if savingDrafts { writer = PDFDraftWriter(store: Self.draftStore, file: url, source: snapshot.bytes) }
        return true
    }

    private func makeSession(_ parsed: ParsedPDF, markups: [PDFMarkup]) -> PDFEditSession {
        let session = PDFEditSession(document: parsed.document, markups: markups, undoManager: undoManager)
        session.didChange = { [weak self] markups in
            guard let self else { return }
            revision += 1
            saveDraft(markups)
            if missedReload { scheduleReload() }
        }
        session.editingChanged = { [weak self] editing in
            guard let self, !editing else { return }
            tab?.editingEnded?()
            if missedReload { scheduleReload() }
        }
        return session
    }

    // MARK: - 草稿

    private func saveDraft(_ markups: [PDFMarkup]) {
        writer?.submit(markups) { [weak self] error in self?.draftFinished(error) }
    }

    private func draftFinished(_ error: (any Error)?) {
        let changed = (draftError == nil) != (error == nil)
        draftError = error
        if changed { WorkspaceWindowController.shared.refreshTab(for: self) }
    }

    /// 把正在输入的字和最后一次改动落进草稿。关标签、退出、导出、移到废纸篓之前都要调。
    @discardableResult
    func finishDraft() -> Bool {
        session?.finishEditing()
        if let writer { draftFinished(writer.flush()) }
        return draftError == nil
    }

    func retryDraft() {
        guard let session else { return }
        saveDraft(session.markups)
    }

    /// 用户看过「原文件变了」的提示：现在的位置就是对的，重新存一份，下次不再提醒。
    func acceptChangedSource() {
        tab?.sourceChanged = false
        retryDraft()
    }

    /// 平常永远是「没有没存的改动」：标注一改就进草稿。只有草稿存不下去时才算脏，关闭和退出时系统才会来问。
    override var isDocumentEdited: Bool { draftError != nil }

    /// NSDocument 看见撤销栈有动静就把文档标脏，关闭时会问要不要存，可原 PDF 从来不存。
    override func updateChangeCount(_ change: NSDocument.ChangeType) {}
    override func updateChangeCount(withToken token: Any, for operation: NSDocument.SaveOperationType) {}

    // MARK: - 外面的程序改了、挪了原文件

    override var canReload: Bool { session?.isEditingText != true && session?.preview == nil && session?.isLocked != true }
    /// SkyFolio 从不写 PDF，用不着替别的程序留旧版；几百 MB 的文件每次重新生成都留一份，磁盘很快就满。
    override var backsUpBeforeReload: Bool { false }

    override func scheduleReload() {
        missedReload = true
        super.scheduleReload()
    }

    override func reload(from url: URL, backups: BackupStore) async throws {
        try await super.reload(from: url, backups: backups)
        // 读新文件的这段时间里用户又开始打字的话，那一份没换上，下次再来。
        if canReload { missedReload = false }
    }

    override func didReload(_ snapshot: Snapshot, from url: URL) {
        guard let parsed = snapshot.pdf, let tab else { return }
        let old = tab.session
        stopReadingText()
        // 撤销栈里记的是旧会话的步骤，页数、纸张都可能变了，不能再退回去。
        undoManager?.removeAllActions()
        let next = makeSession(parsed, markups: old.markups)
        next.page = min(old.page, next.pageSizes.count - 1)
        tab.session = next
        tab.sourceChanged = !old.markups.isEmpty
        writer?.replaceSource(snapshot.bytes)
        revision += 1
    }

    override func didRelocate(to url: URL) {
        guard let session, let writer else { return }
        writer.relocate(to: url, markups: session.markups) { [weak self] error in self?.draftFinished(error) }
    }

    // MARK: - 关闭

    override var windowForSheet: NSWindow? {
        WorkspaceWindowController.shared.contains(self) ? WorkspaceWindowController.shared.window : super.windowForSheet
    }

    override func canClose(withDelegate delegate: Any, shouldClose selector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        let reply = CloseReply(document: self, delegate: delegate as? NSObject, selector: selector, info: contextInfo)
        guard !finishDraft(), let draftError else { return reply.send(true) }
        Self.confirmDiscard(self, draftError) { reply.send($0) }
    }

    private struct CloseReply {
        let document: NSDocument
        let delegate: NSObject?
        let selector: Selector?
        let info: UnsafeMutableRawPointer?

        func send(_ close: Bool) {
            guard let delegate, let selector, delegate.responds(to: selector) else { return }
            typealias Callback = @convention(c) (NSObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?) -> Void
            unsafeBitCast(delegate.method(for: selector), to: Callback.self)(delegate, selector, document, close, info)
        }
    }

    private func presentDiscardAlert(_ error: any Error, answer: @escaping (Bool) -> Void) {
        guard let window = windowForSheet else { return answer(false) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "SkyFolio couldn’t save your additions to “\(displayName ?? "PDF")”.")
        alert.informativeText = String(localized: "\(error.localizedDescription) Export a copy to keep them. If you close this PDF now, your unsaved additions are lost.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Export PDF…"))
        alert.addButton(withTitle: String(localized: "Close Anyway")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] choice in
            answer(choice == .alertThirdButtonReturn)
            if choice == .alertSecondButtonReturn { self?.exportPDF(nil) }
        }
    }

    override func close() {
        finishDraft()
        stopReadingText()
        super.close()
    }
}

/// 在后台解析好的 PDF，交给主线程上的编辑会话。只交一次，交出去以后后台不再碰它，所以可以跨线程。
struct ParsedPDF: @unchecked Sendable {
    let document: PDFDocument
}
