import AppKit
import Observation
import Quartz
import SkyDocs
import SkyDocumentPreview
import SkyFolioTheme
import SkyOfficeEditor
import SkySheetCore
import SkySheetFiles
import SkyWord
import SwiftUI
import UniformTypeIdentifiers

/// AI 改 Word 的一轮。规矩和 Markdown 一样：用户中间改过的，整轮撤销就不许做。
struct WordAIRound {
    let id: UUID
    let initial: WordFile
    let client: String
    var ledger: AIRoundLedger
    var steps = 0
    var changes = 0
    var marksBeforeSteps: [Set<Int>] = []
}

@objc(WordDocument)
final class WordDocument: OfficeDocument {
    private(set) var tab: WordTabModel?
    var editor: WordEditor? { tab?.editor }
    var session: WordEditSession? { tab?.editor.session }
    private var saver: DocumentSaver<WordFile>?
    /// 这次改动属于 AI 的哪一轮，交给历史记录。
    private var savingRound: UUID?
    var aiRound: WordAIRound?
    var aiMarks: Set<Int> = [] { didSet { editor?.markChanged(aiMarks) } }

    override var kind: DocumentKind { .word }
    override var saving: (any OfficeSaving)? { saver }
    override var revision: Int { session?.revision ?? 0 }
    override var isComposing: Bool { session?.isComposing ?? false }
    override var encoder: (@Sendable () throws -> Data)? { (session?.file ?? snapshot?.word).map { file in { try file.encoded() } } }

    nonisolated override func load(_ url: URL) throws -> Snapshot {
        let bytes = try DocumentBytes.read(url, limit: DocxReader.byteLimit)
        return Snapshot(bytes: bytes, model: try DocxReader.read(bytes), markdown: nil, word: try WordFile(bytes))
    }

    override func makeWindowControllers() {
        guard let tab = makeTab() else { return }
        if let fileURL { startSaving(at: fileURL) }
        host(WordViewController(tab: tab))
    }

    /// 建编辑器。整窗截图也走这里，只是不接自动保存。
    func makeTab() -> WordTabModel? {
        guard tab == nil, let file = snapshot?.word else { return tab }
        let editor = WordEditor(file, openLink: { Self.open($0) })
        let tab = WordTabModel(document: self, editor: editor)
        // 恢复出来的、刚新建的，直接能写。
        if fileURL == nil || (try? editor.session.model().blocks.allSatisfy { $0.text.isEmpty }) == true { tab.mode = .edit }
        self.tab = tab
        undoManager = editor.page.view.undoManager
        editor.session.onChange = { [weak self] title, isTyping in self?.edited(title, isTyping: isTyping) }
        return tab
    }

    private static func open(_ link: String) {
        guard let url = URL(string: link), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
        NSWorkspace.shared.open(url)
    }

    private func edited(_ title: String, isTyping: Bool) {
        guard let session else { return }
        saver?.submit(session.file, title: title, isTyping: isTyping, aiRound: savingRound)
        if savingRound == nil, let round = aiRound, round.ledger.expectedRevision != session.revision { tab?.canUndoRound = false }
        saveStateChanged()
    }

    override func startSaving(at url: URL) {
        guard let file = session?.file ?? snapshot?.word, file.lock == nil else { return }
        let bytes = url == fileURL && saver == nil ? snapshot?.bytes ?? Data() : (try? Data(contentsOf: url)) ?? Data()
        let saver = DocumentSaver(url: url, content: file, bytes: bytes, presenter: self)
        saver.onChange = { [weak self] in self?.saveStateChanged() }
        self.saver = saver
        saveStateChanged()
    }

    override func saveStateChanged() {
        tab?.saveProblem = saver?.problem
        if saver?.hasPendingEdits == false {
            RecoveryCoordinator.shared.forget(self)
            tab?.previewIsStale = true
        }
        super.saveStateChanged()
    }

    override func writeNew(to url: URL) throws {
        guard let file = session?.file ?? snapshot?.word else { throw CocoaError(.fileWriteUnknown) }
        try DocumentAutosave.saveNew(file, to: url, history: WorkbookHistory(file: url))
    }

    override func restore(_ bytes: Data, title: String) throws {
        session?.replace(with: try WordFile(bytes), title: title, keepsUndo: true)
    }

    /// 输入法里还没定的字先定下来，等网页把它交过来。最多等半秒：关窗、退出时不能一直卡着。
    override func commitInput() {
        guard let editor, editor.session.isComposing else { return }
        (editor.page.view as Any as? NSTextInputClient)?.unmarkText()
        let deadline = Date(timeIntervalSinceNow: 0.5)
        while editor.session.isComposing, Date() < deadline { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.03))
    }

    override func didReload(_ snapshot: Snapshot, from url: URL) {
        guard let file = snapshot.word else { return }
        aiRound = nil
        aiMarks = []
        tab?.banner = nil
        saver?.rebase(file, bytes: snapshot.bytes)
        session?.replace(with: file, title: "", keepsUndo: false)
        tab?.previewIsStale = true
        RecoveryCoordinator.shared.forget(self)
        WorkspaceWindowController.shared.refreshTab(for: self)
    }

    override func didRelocate(to url: URL) {
        super.didRelocate(to: url)
        tab?.previewIsStale = true
    }

    func adoptRecovery(_ bytes: Data, entry: RecoveryStore.Entry) throws {
        let file = try WordFile(bytes)
        snapshot = Snapshot(bytes: bytes, model: try file.model(), markdown: nil, word: file)
        recoveredFrom = entry.originalPath.map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(entry.displayName)
        displayName = (entry.displayName as NSString).deletingPathExtension + String(localized: " (Recovered)")
        recoveryID = entry.id
        fileType = DocumentKind.word.contentType(for: entry.package ?? "docx") ?? DocumentKind.word.contentTypes[0]
    }

    // MARK: - AI

    override func paintReadBlocks() {
        guard let session else { return }
        editor?.markRead(Set(readBlocks.compactMap { session.names.element(named: $0) }))
    }

    /// AI 的一步改动：进同一条撤销，标出改了哪里。
    func applyAI(_ title: String, round: UUID, _ edit: (inout WordFile) throws -> WordSelection?) throws {
        guard let session else { throw WordEditError.missingParagraph }
        savingRound = round
        defer { savingRound = nil }
        let update = try session.perform(title, edit)
        session.onUpdate?(update)
        tab?.mode = .edit
    }

    /// 跳到 AI 说的那一块。系统预览里指不到某一段，换到编辑那一页。
    func show(_ block: String) {
        guard let editor, let session, let shown = session.shownBlock(named: block)
            ?? (try? session.model())?.annotations.first(where: { $0.id == block })?.anchors.first.flatMap({ session.shownBlock(named: $0) }) else { return }
        tab?.mode = .edit
        editor.show(shown)
    }

    /// 用户正看着哪里、选中了什么。系统预览问不出来。
    func position() async -> MarkdownPreview.Position? {
        guard let tab, tab.mode == .edit, let session, let position = await editor?.page.position() else { return nil }
        let selected: [String] = position.paragraphs.map { range in
            guard !position.text.isEmpty else { return [] }
            return session.blockNames(from: range.start, to: range.end)
        } ?? []
        return MarkdownPreview.Position(block: position.visible.flatMap(session.blockName), selectedBlocks: Array(selected.prefix(40)), selectedText: position.text)
    }

    func undoAIFromBanner() {
        do { try AIWordTools.undoRound(self) }
        catch { tab?.canUndoRound = false }
    }

    // MARK: - 插图

    func chooseImage() {
        guard let window = windowForSheet, let session else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return }
            guard let data = EditorPicture.data(contentsOf: url) else {
                self.presentError(WordEditError.unsupportedImage)
                return
            }
            session.edit(String(localized: "Insert Picture")) { WordSelection(at: try $0.insertImage(data, description: "", in: $1)) }
        }
    }
}

/// Word 标签页里编辑器以外的状态。
@MainActor
@Observable
final class WordTabModel {
    enum Mode { case preview, edit }

    @ObservationIgnored private(set) weak var document: WordDocument?
    let editor: WordEditor
    var mode = Mode.preview
    var saveProblem: String?
    /// 文件写回过了，系统预览还是旧的。
    var previewIsStale = false
    var banner: String?
    var canUndoRound = true

    init(document: WordDocument, editor: WordEditor) {
        self.document = document
        self.editor = editor
    }

    func setMode(_ next: Mode) {
        guard next != mode else { return }
        // 系统预览看的是磁盘上的文件，先把改动写进去。
        if next == .preview { document?.commitInput(); document?.saving?.flush() }
        mode = next
        if next == .edit { editor.page.focus() }
    }
}

@MainActor
final class WordViewController: NSViewController {
    let tab: WordTabModel

    init(tab: WordTabModel) {
        self.tab = tab
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let content = NSHostingView(rootView: WordTabView(tab: tab))
        // 大小听窗口的，道理同 PDFViewController。
        content.sizingOptions = []
        view = content
    }
}

private struct WordTabView: View {
    @Bindable var tab: WordTabModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: Binding(get: { tab.mode }, set: { tab.setMode($0) })) {
                    Text(String(localized: "Preview")).tag(WordTabModel.Mode.preview)
                    Text(String(localized: "Edit")).tag(WordTabModel.Mode.edit)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("word-mode")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            FolioTheme.rule.color.frame(height: 0.5)
            if let problem = tab.saveProblem {
                strip(problem) { Button(String(localized: "Resolve Save Issue…")) { tab.document?.resolveSaveIssue() } }
            }
            if let banner = tab.banner {
                strip(banner) { Button(String(localized: "Undo This Round")) { tab.document?.undoAIFromBanner() }.disabled(!tab.canUndoRound) }
            }
            // 编辑器一直留着：来回切换不丢光标和滚动位置。
            ZStack {
                WordEditorView(editor: tab.editor, chooseImage: { tab.document?.chooseImage() })
                    .opacity(tab.mode == .edit ? 1 : 0)
                    .allowsHitTesting(tab.mode == .edit)
                    .accessibilityHidden(tab.mode != .edit)
                if tab.mode == .preview { SystemPreview(tab: tab) }
            }
        }
    }

    private func strip(_ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 10) {
            Text(text).font(.callout)
            Spacer(minLength: 8)
            button().controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(FolioTheme.peach.color.opacity(0.45))
    }
}

/// 系统的 Quick Look：版面最接近 Word，只能看。
private struct SystemPreview: NSViewRepresentable {
    let tab: WordTabModel

    func makeNSView(context: Context) -> NSView {
        guard let preview = QLPreviewView(frame: .zero, style: .normal) else {
            return NSTextField(labelWithString: String(localized: "The system preview is unavailable."))
        }
        preview.autostarts = true
        preview.previewItem = tab.document?.fileURL as NSURL?
        Task { tab.previewIsStale = false }
        return preview
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard tab.previewIsStale, let preview = view as? QLPreviewView else { return }
        if preview.previewItem?.previewItemURL != tab.document?.fileURL { preview.previewItem = tab.document?.fileURL as NSURL? } else { preview.refreshPreviewItem() }
        Task { tab.previewIsStale = false }
    }
}
