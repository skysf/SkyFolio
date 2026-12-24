import Foundation
import Observation
import SkyDocs
import SkyWord

extension WordEditSession: EditorUndoTarget {}

/// 一份打开着的 Word 文档的编辑器：会话（内容、撤销）加网页（显示、输入）。各端的宿主管文件、保存和面板。
@MainActor
@Observable
public final class WordEditor {
    public let session: WordEditSession
    @ObservationIgnored public private(set) var page: EditorPage!
    /// AI 读过的、改过的块（元素编号）。
    public private(set) var readBlocks: Set<Int> = []
    public private(set) var changedBlocks: Set<Int> = []
    private var selectedBlock: Int?

    public init(_ file: WordFile, openLink: @escaping (String) -> Void) {
        session = WordEditSession(file)
        let session = session
        page = EditorPage(shell: EditorPageStyle.shell(width: session.page.size.width, margin: session.page.size.margin),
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

    public func setLocked(_ locked: Bool) {
        session.isLocked = locked
        page.setEditable(session.canEdit)
    }
}
