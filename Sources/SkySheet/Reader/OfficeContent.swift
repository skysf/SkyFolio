import AppKit
import SkyDocs
import SkyDocumentPreview
import SkyOfficeEditor
import SkyRichText
import SkySheetCore
import SkySheetFiles
import SkySheetMCPKit
import SkySlides
import SwiftUI

/// AI 改文档的一轮。规矩和 Markdown 一样：用户中间改过的，整轮撤销就不许做。
struct OfficeAIRound<File: OfficeFile> {
    let id: UUID
    let initial: File
    let client: String
    var ledger: AIRoundLedger
    var steps = 0
    var changes = 0
    var marksBeforeSteps: [Set<Int>] = []
}

/// 一份打开着的 Word 或 PPT 里面的事：编辑器、保存、AI 的一轮。窗口、标签、菜单（OfficeDocument）只认这些，不分是哪一种文件。
@MainActor
protocol AnyOfficeContent: AnyObject {
    var document: OfficeDocument? { get set }
    var page: EditorPage { get }
    var revision: Int { get }
    var isComposing: Bool { get }
    var canEdit: Bool { get }
    var lockMessage: String? { get }
    /// 刚新建的、还没有内容。
    var isBlank: Bool { get }
    /// 现在的内容写成文件的字节，后台调。
    var encode: @Sendable () throws -> Data { get }
    var saving: (any OfficeSaving)? { get }
    var canUndoRound: Bool { get }
    func model() throws -> DocumentModel
    func editorView(chooseImage: @escaping () -> Void) -> AnyView

    /// 从这个位置开始自动保存。`bytes` 是磁盘上现在的样子。
    func startSaving(at url: URL, bytes: Data)
    func writeNew(to url: URL) throws
    func restore(_ bytes: Data, title: String) throws
    /// 换成磁盘上新的那份，没存的不要了。
    func reload(_ file: any OfficeFile, bytes: Data, at url: URL)
    func setLocked(_ isLocked: Bool)
    func insertPicture(_ data: Data)

    func markRead(_ blocks: Set<String>)
    func clearMarks()
    /// 滚到 AI 说的那一块。找不到返回 false。
    func show(_ block: String) -> Bool
    func position() async -> MarkdownPreview.Position?
    func edit(_ arguments: AIToolArguments) throws -> AIToolResult
    func undo(_ arguments: AIToolArguments) throws -> AIToolResult
    func undoRound() throws
    /// 每一页上有哪些形状、各在哪（PPT）。
    func layout(of blocks: [String]) -> JSONValue?
    var pageSize: (width: Double, height: Double)? { get }
}

@MainActor
final class OfficeContent<File: OfficeFile>: AnyOfficeContent {
    weak var document: OfficeDocument?
    let editor: OfficeEditor<File>
    var session: EditSession<File> { editor.session }
    private(set) var saver: DocumentSaver<File>?
    /// 这次改动属于 AI 的哪一轮，交给历史记录。
    private var savingRound: UUID?
    var round: OfficeAIRound<File>?
    var marks: Set<Int> = [] { didSet { editor.markChanged(marks) } }

    init(_ file: File, openLink: @escaping (String) -> Void) {
        editor = OfficeEditor(file, openLink: openLink)
        editor.session.onChange = { [weak self] title, isTyping in self?.edited(title, isTyping: isTyping) }
    }

    var page: EditorPage { editor.page }
    var revision: Int { session.revision }
    var isComposing: Bool { session.isComposing }
    var canEdit: Bool { session.canEdit }
    var lockMessage: String? { session.file.lockMessage }
    var isBlank: Bool { session.file.isBlank }
    var encode: @Sendable () throws -> Data {
        let file = session.file
        return { @Sendable in try file.encoded() }
    }
    var saving: (any OfficeSaving)? { saver }
    var canUndoRound: Bool { round.map { $0.ledger.onlyAIChanged(currentRevision: session.revision) } ?? false }
    func model() throws -> DocumentModel { try session.model() }
    func editorView(chooseImage: @escaping () -> Void) -> AnyView { AnyView(OfficeEditorView(editor: editor, chooseImage: chooseImage)) }

    // MARK: - 保存

    private func edited(_ title: String, isTyping: Bool) {
        saver?.submit(session.file, title: title, isTyping: isTyping, aiRound: savingRound)
        if savingRound == nil, let round, round.ledger.expectedRevision != session.revision { document?.tab?.canUndoRound = false }
        document?.saveStateChanged()
    }

    func startSaving(at url: URL, bytes: Data) {
        saver = nil
        guard session.file.lockMessage == nil else { return }
        let saver = DocumentSaver(url: url, content: session.file, bytes: bytes, presenter: document)
        saver.onChange = { [weak self] in self?.document?.saveStateChanged() }
        self.saver = saver
    }

    func writeNew(to url: URL) throws { try DocumentAutosave.saveNew(session.file, to: url, history: WorkbookHistory(file: url)) }
    func restore(_ bytes: Data, title: String) throws { session.replace(with: try File(bytes), title: title, keepsUndo: true) }

    func reload(_ file: any OfficeFile, bytes: Data, at url: URL) {
        guard let file = file as? File else { return }
        round = nil
        marks = []
        session.replace(with: file, title: "", keepsUndo: false)
        // 别的程序里加上、解除了编辑限制：能不能改、存不存都跟着变。
        if file.lockMessage == nil, let saver { saver.rebase(file, bytes: bytes) } else { startSaving(at: url, bytes: bytes) }
    }

    func setLocked(_ isLocked: Bool) { editor.setLocked(isLocked) }

    func insertPicture(_ data: Data) { editor.insertPicture(data) }

    // MARK: - AI

    func markRead(_ blocks: Set<String>) { editor.markRead(Set(blocks.compactMap { session.shownBlock(named: $0) })) }

    func clearMarks() { marks = [] }

    /// AI 的一步改动：进同一条撤销。
    func apply(_ title: String, round: UUID, _ edit: (inout File) throws -> RichSelection?) throws {
        savingRound = round
        defer { savingRound = nil }
        let update = try session.perform(title, edit)
        session.onUpdate?(update)
        document?.tab?.mode = .edit
    }

    func show(_ block: String) -> Bool {
        guard let shown = session.shownBlock(named: block)
            ?? (try? session.model())?.annotations.first(where: { $0.id == block })?.anchors.first.flatMap({ session.shownBlock(named: $0) }) else { return false }
        editor.show(shown)
        return true
    }

    /// 用户正看着哪里、选中了什么。
    func position() async -> MarkdownPreview.Position? {
        guard let position = await editor.page.position() else { return nil }
        var selected: [String] = position.paragraphs.map { position.text.isEmpty ? [] : session.blockNames(from: $0.start, to: $0.end) } ?? []
        // 选中的是一整个形状。
        if let object = session.object, let name = session.names.name(of: object) ?? session.file.wholeParagraphs(in: object).first.flatMap({ session.blockName($0.start.paragraph) }) { selected = [name] }
        let place = session.selection.flatMap { session.blockName($0.start.paragraph) }
        return MarkdownPreview.Position(block: position.visible.flatMap(session.blockName) ?? place, selectedBlocks: Array(selected.prefix(40)), selectedText: position.text)
    }

    func edit(_ arguments: AIToolArguments) throws -> AIToolResult { try AIOfficeTools.edit(self, arguments) }
    func undo(_ arguments: AIToolArguments) throws -> AIToolResult { try AIOfficeTools.undo(self, arguments) }
    func undoRound() throws { try AIOfficeTools.undoRound(self) }

    var pageSize: (width: Double, height: Double)? { (session.file as? SlideFile)?.size }

    func layout(of blocks: [String]) -> JSONValue? {
        guard let file = session.file as? SlideFile else { return nil }
        func points(_ value: Double) -> JSONValue { .number((value * 10).rounded() / 10) }
        return .array(blocks.compactMap { name in
            guard let slide = session.names.element(named: name) else { return nil }
            return ["slide": .string(name), "shapes": .array(file.placements(on: slide).map { item in
                ["shape": .string(session.names.shapeName(of: item.shape)), "name": .string(item.name), "x": points(item.frame.x), "y": points(item.frame.y),
                 "width": points(item.frame.width), "height": points(item.frame.height)]
            })]
        })
    }
}
