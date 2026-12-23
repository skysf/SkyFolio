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

    /// 外面改了文件，重新读。顺便问草稿库：这一份是不是用户上次确认过的那份（改坏了又换回来）。
    nonisolated override func load(_ url: URL) throws -> Snapshot {
        var snapshot = try Self.parse(url)
        let draft = try? Self.draftStore.load(for: url, source: snapshot.bytes)
        snapshot.pdf?.isConfirmed = draft.map { !$0.sourceChanged } ?? false
        return snapshot
    }

    private nonisolated static func parse(_ url: URL) throws -> Snapshot {
        // 先记是哪个文件再读：读的时候正好被换掉，下次一比就看得出来。
        let stamp = PDFFileStamp(url)
        let bytes = try DocumentBytes.read(url, limit: PDFSource.byteLimit)
        return Snapshot(bytes: bytes, model: DocumentModel(blocks: []), markdown: nil,
                        pdf: ParsedPDF(document: try PDFEditSession.prepare(bytes), stamp: stamp))
    }

    override func read(from url: URL, ofType typeName: String) throws {
        // NSDocument 在主线程上同步读。WorkbookDocumentController 已经在后台读好了，读不了的也有了结论，都不在这里重来；
        // 只有不经过它的（离屏截图）才现读。
        try MainActor.assumeIsolated {
            let opened: Prepared
            do { opened = try Self.prepared.removeValue(forKey: url.standardizedFileURL)?.get() ?? Prepared(url) } catch {
                // 系统报的是「某某文件打不开」，只会接上 failureReason；不给的话用户不知道是因为有密码。
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                              userInfo: [NSLocalizedFailureReasonErrorKey: error.localizedDescription, NSUnderlyingErrorKey: error])
            }
            loadedDraft = opened.draft
            snapshot = opened.snapshot
            // 读完到现在这一会儿文件又变了：先打开，再照「外面改了文件」在后台换成新的。
            missedReload = opened.snapshot.pdf?.stamp != PDFFileStamp(url)
        }
    }

    /// 读一份 PDF 的全部重活：读字节、解析、算哈希找草稿。大文件、交叉引用表坏掉的文件要好几秒。
    struct Prepared: Sendable {
        fileprivate let snapshot: Snapshot
        fileprivate let draft: Result<PDFDraftStore.Draft?, any Error>

        nonisolated init(_ url: URL) throws {
            let snapshot = try SkyPDFDocument.parse(url)
            self.snapshot = snapshot
            draft = Result { try SkyPDFDocument.draftStore.load(for: url, source: snapshot.bytes) }
        }
    }

    /// 后台读好、等着马上被 read(from:ofType:) 取走的。
    static var prepared: [URL: Result<Prepared, any Error>] = [:]

    override func makeWindowControllers() {
        guard prepareSession(savingDrafts: true), let tab else { return }
        host(PDFViewController(tab: tab))
        if missedReload { scheduleReload() }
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
        if savingDrafts { writer = PDFDraftWriter(store: Self.draftStore, file: url, source: tab.sourceChanged ? nil : snapshot.bytes) }
        return true
    }

    private func makeSession(_ parsed: ParsedPDF, markups: [PDFMarkup]) -> PDFEditSession {
        let session = PDFEditSession(document: parsed.document, markups: markups, undoManager: undoManager)
        session.didChange = { [weak self] markups in
            guard let self else { return }
            revision += 1
            // 标注全删光了，就没有位置要核对了。
            if markups.isEmpty, tab?.sourceChanged == true { confirmPositions() }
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
        saveDraft(session.draftMarkups)
    }

    /// 用户看过「原文件变了」的提示：现在的位置就是对的，按新的原文件重新存一份，下次不再提醒。
    func acceptChangedSource() {
        confirmPositions()
        retryDraft()
    }

    private func confirmPositions() {
        tab?.sourceChanged = false
        session?.confirmPositions()
        writer?.replaceSource(snapshot?.bytes)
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
        old.didChange = nil
        old.editingChanged = nil
        // 从草稿的样子接着来：原来的页码、位置还在里面，文件换回来时能回到原处。
        let next = makeSession(parsed, markups: old.draftMarkups)
        next.page = min(old.page, next.pageSizes.count - 1)
        tab.session = next
        // 没确认之前，草稿里仍记旧的那份原文件：就这么关掉，下次打开还要提示。
        let confirmed = parsed.isConfirmed || next.markups.isEmpty
        tab.sourceChanged = !confirmed
        writer?.replaceSource(confirmed ? snapshot.bytes : nil)
        revision += 1
        // 正开着的导出选项说的是旧的那份，换成新的，让用户再看一遍。
        if tab.exportRequest != nil { tab.exportRequest = PDFExportRequest(session: next, source: snapshot.bytes, afterChange: true) }
    }

    override func didRelocate(to url: URL) {
        guard let session, let writer else { return }
        writer.relocate(to: url, markups: session.draftMarkups) { [weak self] error in self?.draftFinished(error) }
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
    /// 读的是磁盘上的哪个文件。改了名、通知还没到时，靠它认出导出的位置正是原文件。
    let stamp: PDFFileStamp?
    /// 重新读到的正是用户上次确认过位置的那一份。
    var isConfirmed = false
}
