import Foundation
import Observation
import SkyDocs
import SkySheetFiles
import SkySlides
import SkyWord

/// 能在编辑器里打开、能自动保存的文件：Word、PPT。各自说清楚页面长什么样。
public protocol OfficeFile: EditableFile, AutosaveContent {
    static var kind: DocumentKind { get }
    /// 界面自检用的名字：`word-page`、`slides-page`。
    static var tag: String { get }
    /// 页面的壳和脚本。
    var pageShell: String { get }
    static var pageScript: String { get }
}

extension WordFile: OfficeFile {
    public static var kind: DocumentKind { .word }
    public static var tag: String { "word" }
    public var pageShell: String {
        let size = WordPage(self).size
        return EditorPageStyle.document(width: size.width, margin: size.margin)
    }
    public static var pageScript: String { EditorScript.source }
}

extension SlideFile: OfficeFile {
    public static var kind: DocumentKind { .slides }
    public static var tag: String { "slides" }
    public var pageShell: String { EditorPageStyle.deck }
    public static var pageScript: String { SlideScript.source + EditorScript.source }
}

extension EditSession: EditorUndoTarget {}

public typealias WordEditor = OfficeEditor<WordFile>
public typealias SlideEditor = OfficeEditor<SlideFile>

/// 一份打开着的文档的编辑器：会话（内容、撤销）加网页（显示、输入）。各端的宿主管文件、保存和面板。
@MainActor
@Observable
public final class OfficeEditor<File: OfficeFile> {
    public let session: EditSession<File>
    @ObservationIgnored public private(set) var page: EditorPage!
    /// AI 读过的、改过的块（元素编号）。
    public private(set) var readBlocks: Set<Int> = []
    public private(set) var changedBlocks: Set<Int> = []
    private var selectedBlock: Int?

    public init(_ file: File, openLink: @escaping (String) -> Void) {
        session = EditSession(file)
        let session = session
        page = EditorPage(shell: file.pageShell, script: File.pageScript,
                          image: { [weak session] in session?.file.image($0, in: $1) },
                          content: { [weak session] in (session?.page.html() ?? "", session?.canEdit ?? false) },
                          handle: { [weak session] in session?.handle($0) ?? [:] })
        page.view.editorUndo.target = session
        session.onUpdate = { [weak self] update in
            guard let self else { return }
            page.apply(update)
            // 整份换过（重新载入、恢复旧版）：能不能改可能也变了。
            if update["html"] != nil { page.setEditable(self.session.canEdit) }
        }
        session.onOpenLink = openLink
    }

    public func markRead(_ ids: Set<Int>) {
        readBlocks = ids
        paint()
    }

    public func markChanged(_ ids: Set<Int>) {
        changedBlocks = ids
        paint()
    }

    /// 滚到这一块，框出来。
    public func show(_ block: Int) {
        selectedBlock = block
        paint()
        page.show(block)
    }

    private func paint() { page.mark(read: readBlocks, changed: changedBlocks, selected: selectedBlock) }

    /// 工具栏上的「图片」：Word 插在光标处，PPT 放到正看着的那一页上。
    public func insertPicture(_ data: Data) {
        if let slides = session as? EditSession<SlideFile> {
            guard let slide = slides.section ?? slides.file.slides.first?.id else { return }
            slides.act { EditOutcome(String(localized: "Insert Picture"), object: try $0.addPicture(data, description: "", to: slide)) }
        } else {
            session.edit(String(localized: "Insert Picture")) { RichSelection(at: try $0.insertImage(data, description: "", in: $1)) }
        }
    }

    public func setLocked(_ locked: Bool) {
        session.isLocked = locked
        page.setEditable(session.canEdit)
    }
}
