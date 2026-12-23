import AppKit
import Observation
import SkyFolioTheme
import SkyPDF
import SkyPDFEditor
import SwiftUI

struct PDFExportFailure: Error {
    let reason: String
    /// 从目标位置换下来、放不回去的文件留在了哪里。
    var kept: [URL] = []

    init(_ error: any Error) {
        reason = error.localizedDescription
        if case PDFExportTargetError.kept(_, let places) = error { kept = places }
    }
}

/// PDF 标签页里除了编辑器以外的状态：提示条、导出面板。
@MainActor
@Observable
final class PDFTabModel {
    @ObservationIgnored private(set) weak var document: SkyPDFDocument?
    /// 原文件被别的程序改了以后换成新的一份。
    var session: PDFEditSession
    /// 草稿存下以后原 PDF 又变过，标注的位置可能对不上了。
    var sourceChanged = false
    var draftError: String?
    var problem: String?
    /// 正在后台做的事，显示在提示条上。一次只做一件。
    var working: String?
    var isBusy: Bool { working != nil }
    /// 导出选项开着时的那份内容。
    var exportRequest: PDFExportRequest?
    var exportResult: Result<URL, PDFExportFailure>?
    /// 输入框收起以后，键盘要还给文档视图，不然接着按删除键、⌘Z 都没反应。
    @ObservationIgnored var editingEnded: (() -> Void)?

    init(document: SkyPDFDocument, session: PDFEditSession) {
        self.document = document
        self.session = session
    }
}

/// PDF 标签页：上面是提示条，下面是三端共用的编辑器。菜单命令和键盘在这里接。
@MainActor
final class PDFViewController: NSViewController, NSMenuItemValidation {
    private let tab: PDFTabModel

    init(tab: PDFTabModel) {
        self.tab = tab
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let container = PDFKeyView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        container.handleKey = { [weak self] in self?.handle($0) ?? false }
        let content = NSHostingView(rootView: PDFTabView(tab: tab))
        // 大小听窗口的。默认会把 SwiftUI 内容的大小变成约束，窗口会被撑开（见 WorkbookViewController）。
        content.sizingOptions = []
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        tab.editingEnded = { [weak container] in container?.takeKeyboardBack() }
        view = container
    }

    var isEditingText: Bool { tab.session.isEditingText }
    func finishEditing() { tab.session.finishEditing() }

    // MARK: - 键盘

    /// 打字时按键由输入框先收走，走不到这里，删除键不会把整个标注删掉。
    private func handle(_ event: NSEvent) -> Bool {
        let session = tab.session
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.specialKey {
        case .delete, .backspace, .deleteForward:
            guard session.selection != nil else { return false }
            session.deleteSelection()
        case .carriageReturn, .enter:
            guard session.selection != nil else { return false }
            session.beginEditing()
        case .pageDown: session.page = min(session.page + 1, session.pageSizes.count - 1)
        case .pageUp: session.page = max(session.page - 1, 0)
        case .home: session.page = 0
        case .end: session.page = session.pageSizes.count - 1
        default:
            guard event.charactersIgnoringModifiers == "\u{1b}", session.selection != nil else { return false }
            session.selection = nil
        }
        return true
    }

    // MARK: - 菜单

    /// 正在打字时 ⌘Z 先退字，和别处的文本框一样；输入框自己不接这个命令。
    private var typing: UndoManager? {
        guard tab.session.isEditingText, let input = view.window?.firstResponder as? NSTextView, input.isDescendant(of: view) else { return nil }
        return input.undoManager
    }

    @objc func undo(_ sender: Any?) {
        guard let typing else { return tab.session.undo() }
        if typing.canUndo { typing.undo() }
    }

    @objc func redo(_ sender: Any?) {
        guard let typing else { return tab.session.redo() }
        if typing.canRedo { typing.redo() }
    }

    @objc func delete(_ sender: Any?) { tab.session.deleteSelection() }
    @objc func zoomIn(_ sender: Any?) { tab.session.canvas?.zoomIn() }
    @objc func zoomOut(_ sender: Any?) { tab.session.canvas?.zoomOut() }
    @objc func resetZoom(_ sender: Any?) { tab.session.canvas?.actualSize() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let session = tab.session
        switch item.action {
        case #selector(undo(_:)) where typing != nil:
            item.title = String(localized: "Undo")
            return typing?.canUndo ?? false
        case #selector(redo(_:)) where typing != nil:
            item.title = String(localized: "Redo")
            return typing?.canRedo ?? false
        case #selector(undo(_:)):
            item.title = session.canUndo ? session.undoManager?.undoMenuItemTitle ?? String(localized: "Undo") : String(localized: "Undo")
            return session.canUndo && !session.isLocked
        case #selector(redo(_:)):
            item.title = session.canRedo ? session.undoManager?.redoMenuItemTitle ?? String(localized: "Redo") : String(localized: "Redo")
            return session.canRedo && !session.isLocked
        case #selector(delete(_:)): return session.selection != nil && !session.isEditingText && !session.isLocked
        default: return true
        }
    }
}

/// 接键盘的底层视图。SwiftUI 里的东西大多不当第一响应者，按键要有个地方落下来。
final class PDFKeyView: NSView {
    var handleKey: ((NSEvent) -> Bool)?
    private var clicks: Any?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if handleKey?(event) != true { super.keyDown(with: event) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let clicks { NSEvent.removeMonitor(clicks) }
        clicks = nil
        guard window != nil else { return }
        // 分屏时焦点可能还在另一边的编辑器里：点了这边的标注再按删除键，删掉的会是那边的字。
        clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.clicked(event) }
            return event
        }
    }

    func clicked(_ event: NSEvent) {
        guard let window, event.window === window, !isHiddenOrHasHiddenAncestor,
              visibleRect.contains(convert(event.locationInWindow, from: nil)), !ownsKeyboard else { return }
        window.makeFirstResponder(self)
    }

    private var ownsKeyboard: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false }

    /// 打完字就把键盘从输入框接过来，不等它被拿走：什么时候拿走由 SwiftUI 定，等早了等于没接，之后焦点落到窗口上，
    /// 删除键就没反应了。键盘已经在别处（比如另一边分屏）就不抢。
    func takeKeyboardBack() {
        guard let window, window.firstResponder === window || ownsKeyboard else { return }
        window.makeFirstResponder(self)
    }
}

private struct PDFTabView: View {
    @Bindable var tab: PDFTabModel
    /// 页码面板收起来以后才能弹保存面板：一个窗口同一时间只放得下一个。
    @State private var chosen: PDFPageChoice?

    var body: some View {
        VStack(spacing: 0) {
            notices
            PDFEditorView(session: tab.session, chooseImage: { tab.document?.chooseImage() }, export: { tab.document?.exportPDF(nil) })
        }
        .background(FolioTheme.paper.color)
        // 不用 sheet(item:)：原文件变了要换一份内容，面板不该关了又开。
        .sheet(isPresented: Binding(get: { tab.exportRequest != nil }, set: { if !$0 { tab.exportRequest = nil } }), onDismiss: {
            guard let chosen else { return }
            self.chosen = nil
            tab.document?.chooseExportDestination(chosen.request, pages: chosen.pages)
        }) {
            if let request = tab.exportRequest {
                PDFExportOptionsView(request, cancel: { tab.exportRequest = nil }, export: { pages in
                    chosen = PDFPageChoice(request: request, pages: pages)
                    tab.exportRequest = nil
                })
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if let error = tab.draftError {
            PDFNotice(String(localized: "Your additions aren’t saved on this Mac. \(error)"), warning: true) {
                Button(String(localized: "Try Again")) { tab.document?.retryDraft() }
            }
        }
        if tab.sourceChanged {
            PDFNotice(String(localized: "This PDF changed after you marked it up. Check that your additions are still in the right place."), warning: true) {
                Button(String(localized: "OK")) { tab.document?.acceptChangedSource() }
            }
        }
        if let problem = tab.problem {
            PDFNotice(problem, warning: true) { Button(String(localized: "OK")) { tab.problem = nil } }
        }
        if let working = tab.working {
            PDFNotice(working) { ProgressView().controlSize(.small) }
        }
        switch tab.exportResult {
        case .success(let url):
            PDFNotice(String(localized: "Exported “\(url.lastPathComponent)”.")) {
                Button(String(localized: "Open")) { WorkspaceController.shared.openFile(url: url) }
                Button(String(localized: "Show in Finder")) { WorkspaceController.shared.revealInFinder(url) }
                Button(String(localized: "Dismiss")) { tab.exportResult = nil }
            }
        case .failure(let failure):
            // 有文件留在别处时，目标位置可能已经是新的那份，不能说什么都没导出。
            PDFNotice(failure.kept.isEmpty ? String(localized: "Nothing was exported. \(failure.reason)") : failure.reason, warning: true) {
                if let kept = failure.kept.first {
                    Button(String(localized: "Show in Finder")) { WorkspaceController.shared.revealInFinder(kept) }
                }
                Button(String(localized: "OK")) { tab.exportResult = nil }
            }
        case nil: EmptyView()
        }
    }
}

private struct PDFPageChoice {
    let request: PDFExportRequest
    let pages: [Int]?
}

private struct PDFNotice<Actions: View>: View {
    let text: String
    let warning: Bool
    let actions: Actions

    init(_ text: String, warning: Bool = false, @ViewBuilder actions: () -> Actions) {
        self.text = text
        self.warning = warning
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 10) {
            if warning { Image(systemName: "exclamationmark.triangle").foregroundStyle(FolioTheme.accent.color) }
            Text(text).font(.system(size: 12)).foregroundStyle(FolioTheme.ink.color).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            actions.controlSize(.small).fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(FolioTheme.peach.color.opacity(warning ? 0.8 : 0.45))
        .overlay(alignment: .bottom) { FolioTheme.rule.color.frame(height: 0.5) }
    }
}
