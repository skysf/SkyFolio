import AppKit
import Observation
import SkyDocs
import SkyFolioTheme
import SwiftUI

/// 工作区窗口中的一个已打开文档标签。文档仍由 NSDocumentController 正常管理生命周期与保存安全。
/// 显式缓存并同步标题、扩展名与未保存状态，避免非响应式 NSDocument 变化无法刷新 SwiftUI 标签栏和分屏头。
@MainActor
@Observable
final class WorkspaceTab: Identifiable {
    let id: ObjectIdentifier
    @ObservationIgnored weak var document: NSDocument?
    @ObservationIgnored let viewController: NSViewController

    var title: String
    var fileExtension: String
    var kind: DocumentKind?
    var isEdited: Bool
    var filePath: String?

    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init(document: NSDocument, viewController: NSViewController) {
        self.id = ObjectIdentifier(document)
        self.document = document
        self.viewController = viewController
        self.title = Self.resolveTitle(for: document)
        self.fileExtension = Self.resolveExtension(for: document)
        self.kind = document.fileURL.flatMap(DocumentKind.init(url:))
        self.isEdited = document.isDocumentEdited
        self.filePath = document.fileURL?.standardizedFileURL.path

        let tabID = self.id
        observations = [
            document.observe(\.fileURL, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.syncFromDocument()
                    WorkspaceWindowController.shared.updateWindowTitleIfNeeded(for: tabID)
                }
            },
            document.observe(\.displayName, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.syncFromDocument()
                    WorkspaceWindowController.shared.updateWindowTitleIfNeeded(for: tabID)
                }
            },
        ]
    }

    func syncFromDocument() {
        guard let document else { return }
        title = Self.resolveTitle(for: document)
        fileExtension = Self.resolveExtension(for: document)
        kind = document.fileURL.flatMap(DocumentKind.init(url:))
        isEdited = document.isDocumentEdited
        filePath = document.fileURL?.standardizedFileURL.path
    }

    private static func resolveTitle(for document: NSDocument) -> String {
        document.fileURL?.lastPathComponent ?? document.displayName ?? String(localized: "Untitled")
    }

    private static func resolveExtension(for document: NSDocument) -> String {
        if let ext = document.fileURL?.pathExtension.lowercased(), !ext.isEmpty { return ext }
        if let reader = document as? ReadOnlyDocument {
            return reader.kind.rawValue
        }
        return "xlsx"
    }
}

/// 顶栏多标签和分屏的响应式状态。
@MainActor
@Observable
final class WorkspaceTabState {
    var tabs: [WorkspaceTab] = []
    /// nil 表示当前停留在 Home 主页标签。
    var activeTabID: ObjectIdentifier?
    var isSidebarCollapsed = false
    var isSplitView = false
    var secondaryTabID: ObjectIdentifier?

    var activeTab: WorkspaceTab? {
        guard let activeTabID else { return nil }
        return tabs.first { $0.id == activeTabID }
    }

    var secondaryTab: WorkspaceTab? {
        guard isSplitView, let secondaryTabID, secondaryTabID != activeTabID else { return nil }
        return tabs.first { $0.id == secondaryTabID }
    }
}

/// 桥接 AppKit 的 `NSDocument.canClose(withDelegate:shouldClose:contextInfo:)` 回调，
/// 完整走完自动保存刷新、未另存/恢复副本保存、外部修改确认和 CSV 格式提醒。
@MainActor
private final class DocumentCloseProbe: NSObject {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var retainSelf: DocumentCloseProbe?

    static func canClose(_ document: NSDocument) async -> Bool {
        await withCheckedContinuation { continuation in
            let probe = DocumentCloseProbe()
            probe.continuation = continuation
            probe.retainSelf = probe
            document.canClose(
                withDelegate: probe,
                shouldClose: #selector(DocumentCloseProbe.document(_:shouldClose:contextInfo:)),
                contextInfo: nil
            )
        }
    }

    @objc func document(_ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) {
        let cont = continuation
        continuation = nil
        retainSelf = nil
        cont?.resume(returning: shouldClose)
    }
}

/// 方案 B 统一工作区主窗口：左侧可折叠项目与文件树 + 顶部多标签栏 + 主内容区（主页 / 单文档 / 同窗分屏）。
@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    static let shared = WorkspaceWindowController()

    /// 后台 UI 自检和截图/测速模式不启动交互窗口，继续沿用各自独立文档窗口路径。
    /// 这时一个窗口都不许放上屏幕：作者正在用这台 Mac。凡是要把窗口摆出来的地方都先问它。
    static var usesUnifiedWindow: Bool { NSApp.activationPolicy() != .prohibited }

    /// 真窗口建出来过没有。它的 init 读写窗口位置（UserDefaults 的 SkyFolioWorkspace），整窗截图用自己的离屏窗口，
    /// 拍完核对这里还是 false（WorkspaceSnapshot）。
    private(set) static var didCreateShared = false

    let tabState = WorkspaceTabState()
    private let rootController: WorkspaceRootViewController
    private var isClosingWindow = false
    private var closingTabIDs: Set<ObjectIdentifier> = []
    private var nonInteractivePresentationDepth = 0

    /// MCP 后台打开文件期间为 true：不提交其他工作簿未确认草稿、不激活应用抢焦点，也不触发后台启动后的恢复弹窗。
    var isNonInteractivePresentation: Bool { nonInteractivePresentationDepth > 0 }

    func performNonInteractive<T>(_ body: () async throws -> T) async rethrows -> T {
        nonInteractivePresentationDepth += 1
        defer { nonInteractivePresentationDepth -= 1 }
        return try await body()
    }

    private init() {
        Self.didCreateShared = true
        let controller = WorkspaceRootViewController(tabState: tabState)
        self.rootController = controller
        let window = NSWindow(contentViewController: controller)
        window.title = "SkyFolio"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 1220, height: 760))
        window.minSize = NSSize(width: 680, height: 420)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = FolioTheme.paper.native
        super.init(window: window)
        window.delegate = self
        if !window.setFrameUsingName("SkyFolioWorkspace") { window.center() }
        windowFrameAutosaveName = "SkyFolioWorkspace"
        if window.frame.width < window.minSize.width || window.frame.height < window.minSize.height {
            window.setContentSize(NSSize(width: 1220, height: 760))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// 分屏时以当前键盘焦点所在窗格为准，否则回落到顶部激活标签。
    var focusedTab: WorkspaceTab? {
        rootController.focusedTab(in: window)
    }

    var focusedDocument: NSDocument? { focusedTab?.document }

    var activeDocument: NSDocument? { focusedDocument ?? tabState.activeTab?.document }

    func contains(_ document: NSDocument) -> Bool {
        let key = ObjectIdentifier(document)
        return tabState.tabs.contains { $0.id == key }
    }

    func showHome(activating: Bool = true) {
        WorkspaceController.shared.refresh()
        AIClientDirectory.shared.refresh()
        tabState.activeTabID = nil
        tabState.isSplitView = false
        rootController.syncContent()
        updateWindowTitle()
        presentWindow(activating: activating)
    }

    /// 保证工作区窗口在前台可见，但不打断用户正在查看的文档标签（如打开新建文件或 AI 连接面板时）。
    func ensureWindowVisible(activating: Bool = true) {
        presentWindow(activating: activating)
    }

    func showHomeTab() {
        tabState.activeTabID = nil
        tabState.isSplitView = false
        rootController.syncContent()
        updateWindowTitle()
    }

    /// 把打开的 NSDocument 接入统一窗口的标签栏；已在标签里则直接切过去。
    func host(_ document: NSDocument, viewController: NSViewController, activate: Bool = true) {
        let key = ObjectIdentifier(document)
        if let existing = tabState.tabs.first(where: { $0.id == key }) {
            existing.syncFromDocument()
        } else {
            tabState.tabs.append(WorkspaceTab(document: document, viewController: viewController))
        }
        let effectiveActivate = activate && !(isNonInteractivePresentation && rootController.hasActiveCellDraft)
        if effectiveActivate {
            let previousActive = tabState.activeTabID
            tabState.activeTabID = key
            if tabState.isSplitView, tabState.secondaryTabID == key {
                if let previousActive, previousActive != key, tabState.tabs.contains(where: { $0.id == previousActive }) {
                    tabState.secondaryTabID = previousActive
                } else {
                    tabState.secondaryTabID = tabState.tabs.first { $0.id != key }?.id
                    if tabState.secondaryTabID == nil { tabState.isSplitView = false }
                }
            }
        }
        if let url = document.fileURL { WorkspaceController.shared.recordOpen(url) }
        rootController.syncContent(commitPendingEdits: false)
        updateWindowTitle()
        presentWindow(activating: false)
    }

    /// 文档就地另存、外部改名或脏状态变化时，主动把状态同步到标签与窗口标题。
    func refreshTab(for document: NSDocument) {
        let key = ObjectIdentifier(document)
        guard let tab = tabState.tabs.first(where: { $0.id == key }) else { return }
        tab.syncFromDocument()
        updateWindowTitleIfNeeded(for: key)
    }

    func updateWindowTitleIfNeeded(for tabID: ObjectIdentifier) {
        if tabState.activeTabID == tabID || focusedTab?.id == tabID {
            updateWindowTitle()
        }
    }

    func selectTab(_ id: ObjectIdentifier?, commitPendingEdits: Bool = true) {
        let previousActive = tabState.activeTabID
        if id == nil {
            tabState.activeTabID = nil
            tabState.isSplitView = false
            tabState.secondaryTabID = nil
        } else if tabState.isSplitView, tabState.secondaryTabID == id {
            // 激活当前分屏中的副窗格标签时，保留原来的并排配对并仅对调主副窗格，避免换掉正在对照的另一份文档。
            tabState.activeTabID = id
            if let previousActive, previousActive != id, tabState.tabs.contains(where: { $0.id == previousActive }) {
                tabState.secondaryTabID = previousActive
            } else {
                tabState.secondaryTabID = tabState.tabs.first { $0.id != id }?.id
                if tabState.secondaryTabID == nil { tabState.isSplitView = false }
            }
        } else {
            tabState.activeTabID = id
        }
        rootController.syncContent(commitPendingEdits: commitPendingEdits)
        // 即使分屏的两个窗格集合未变（syncContent 未重建视图），点击顶栏主标签也必须把键盘焦点移回该窗格。
        if commitPendingEdits, let target = tabState.activeTab {
            rootController.focusPane(for: target)
        }
        updateWindowTitle()
    }

    /// 交互式重新打开或切换已打开文档（侧栏、访达、打开面板经 `NSDocument.showWindows()` 进入）：
    /// 若文档当前正在分屏的副窗格中，立刻把键盘焦点移入该窗格，确保后续输入与 ⌘S / ⌘W 作用于它。
    /// MCP 后台调用（`open_file` / `create_file`）走非交互式路径，直接委托给 `focusTab(for:)`，绝不提交草稿或抢焦点。
    @discardableResult
    func revealTab(for document: NSDocument) -> Bool {
        if isNonInteractivePresentation {
            return focusTab(for: document)
        }
        let key = ObjectIdentifier(document)
        guard let tab = tabState.tabs.first(where: { $0.id == key }) else { return false }
        if tabState.isSplitView, tabState.secondaryTabID == key {
            rootController.focusPane(for: tab)
            updateWindowTitle()
        } else if tabState.activeTabID != key {
            selectTab(key, commitPendingEdits: true)
        } else {
            rootController.focusPane(for: tab)
            updateWindowTitle()
        }
        presentWindow(activating: true)
        return true
    }

    /// AI 的 `show` 或非交互式 `open_file` 调用时：切到对应标签并把工作区窗口带到前面但不抢键盘焦点；
    /// 若用户当前正在可见工作簿里进行格内输入，保留用户所在标签与键盘焦点，避免后续按键落到另一份工作簿。
    @discardableResult
    func focusTab(for document: NSDocument) -> Bool {
        let key = ObjectIdentifier(document)
        guard tabState.tabs.contains(where: { $0.id == key }) else { return false }
        let alreadyVisible = (tabState.activeTabID == key) || (tabState.isSplitView && tabState.secondaryTabID == key)
        if !alreadyVisible, !rootController.hasActiveCellDraft {
            selectTab(key, commitPendingEdits: false)
        }
        presentWindow(activating: false)
        return true
    }

    /// 在右侧分屏打开文档；若调用方记录了打开前正在看的标签，优先与该标签并排对照。
    func openInSplit(_ document: NSDocument, alongside primaryID: ObjectIdentifier? = nil) {
        let key = ObjectIdentifier(document)
        guard tabState.tabs.contains(where: { $0.id == key }) else { return }
        if let primaryID, primaryID != key, tabState.tabs.contains(where: { $0.id == primaryID }) {
            tabState.activeTabID = primaryID
            tabState.secondaryTabID = key
            tabState.isSplitView = true
        } else if tabState.activeTabID == nil || tabState.activeTabID == key {
            if let other = tabState.tabs.first(where: { $0.id != key }) {
                tabState.activeTabID = other.id
                tabState.secondaryTabID = key
                tabState.isSplitView = true
            } else {
                tabState.activeTabID = key
                tabState.secondaryTabID = nil
                tabState.isSplitView = false
            }
        } else {
            tabState.secondaryTabID = key
            tabState.isSplitView = true
        }
        rootController.syncContent()
        updateWindowTitle()
    }

    func toggleSidebar() {
        tabState.isSidebarCollapsed.toggle()
        rootController.syncSidebarVisibility()
    }

    func toggleSplitView() {
        guard let active = tabState.activeTabID else { return }
        if tabState.isSplitView {
            tabState.isSplitView = false
            tabState.secondaryTabID = nil
            rootController.syncContent()
            updateWindowTitle()
            return
        }
        if let other = tabState.tabs.first(where: { $0.id != active }) {
            tabState.secondaryTabID = other.id
            tabState.isSplitView = true
            rootController.syncContent()
            updateWindowTitle()
        } else {
            WorkspaceController.shared.statusNotice = String(localized: "Open a second file to compare side by side.")
        }
    }

    func focusPane(for tab: WorkspaceTab) {
        rootController.focusPane(for: tab)
        updateWindowTitle()
    }

    /// 走 NSDocument.canClose 完整保存确认链：只有保存成功或用户明确丢弃后才关闭标签与文档。
    func closeTab(_ id: ObjectIdentifier) {
        guard !isClosingWindow, !closingTabIDs.contains(id) else { return }
        guard let tab = tabState.tabs.first(where: { $0.id == id }) else { return }
        guard tab.document != nil else {
            removeTabRecord(id)
            return
        }
        closingTabIDs.insert(id)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.closingTabIDs.remove(id) }
            _ = await self.performCloseTab(id)
        }
    }

    @discardableResult
    func performCloseTab(_ id: ObjectIdentifier) async -> Bool {
        guard let tab = tabState.tabs.first(where: { $0.id == id }) else { return true }
        guard let document = tab.document else {
            removeTabRecord(id)
            return true
        }
        if let workbook = document as? WorkbookDocument {
            workbook.session?.commitEditing(groupUndo: true)
            workbook.finishAutosave()
        }
        tab.syncFromDocument()
        if document.isDocumentEdited,
           tabState.activeTabID != id,
           !(tabState.isSplitView && tabState.secondaryTabID == id) {
            selectTab(id)
        }
        let approved = await DocumentCloseProbe.canClose(document)
        guard approved else {
            tab.syncFromDocument()
            updateWindowTitle()
            return false
        }
        removeTabRecord(id, commitPendingEdits: false)
        document.close()
        return true
    }

    func closeActiveTabOrWindow() {
        if let tab = focusedTab ?? tabState.activeTab {
            closeTab(tab.id)
        } else {
            window?.performClose(nil)
        }
    }

    /// 文档自身关闭（如恢复、L3 移入废纸篓或退出）时从标签栏移除；绝不替其他无关工作簿提交格内草稿。
    func detach(_ document: NSDocument) {
        removeTabRecord(ObjectIdentifier(document), commitPendingEdits: false)
    }

    private func removeTabRecord(_ id: ObjectIdentifier, commitPendingEdits: Bool = false) {
        guard let index = tabState.tabs.firstIndex(where: { $0.id == id }) else { return }
        tabState.tabs.remove(at: index)
        if tabState.activeTabID == id {
            if tabState.tabs.isEmpty {
                tabState.activeTabID = nil
            } else if tabState.isSplitView, let sec = tabState.secondaryTabID,
                      tabState.tabs.contains(where: { $0.id == sec }) {
                tabState.activeTabID = sec
            } else {
                let nextIndex = min(index, tabState.tabs.count - 1)
                tabState.activeTabID = tabState.tabs[nextIndex].id
            }
        }
        if tabState.tabs.count < 2 {
            tabState.isSplitView = false
            tabState.secondaryTabID = nil
        } else if tabState.secondaryTabID == id || tabState.secondaryTabID == tabState.activeTabID {
            tabState.secondaryTabID = tabState.tabs.first { $0.id != tabState.activeTabID }?.id
            if tabState.secondaryTabID == nil { tabState.isSplitView = false }
        }
        rootController.syncContent(commitPendingEdits: commitPendingEdits)
        updateWindowTitle()
    }

    private func presentWindow(activating: Bool) {
        guard Self.usesUnifiedWindow else { return }
        if activating {
            showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        } else {
            window?.orderFrontRegardless()
        }
    }

    private func updateWindowTitle() {
        if let tab = focusedTab ?? tabState.activeTab {
            window?.title = "\(tab.title) — SkyFolio"
            window?.isDocumentEdited = tab.isEdited
        } else {
            window?.title = "SkyFolio"
            window?.isDocumentEdited = false
        }
    }

    // MARK: - NSWindowDelegate & 菜单命令转发

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !tabState.tabs.isEmpty else { return true }
        guard !isClosingWindow else { return false }

        isClosingWindow = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isClosingWindow = false }

            // 循环检查直到当前所有打开的标签（包含等待期间新接入的文档）都通过 canClose 审核，
            // 且已审核的工作簿没有在等待期间再次发生新编辑，再一次性关闭所有文档和窗口。
            var reviewedRevisions: [ObjectIdentifier: Int?] = [:]
            while true {
                if let pending = self.tabState.tabs.first(where: { reviewedRevisions[$0.id] == nil }) {
                    guard let document = pending.document else {
                        self.removeTabRecord(pending.id)
                        continue
                    }
                    if let workbook = document as? WorkbookDocument {
                        workbook.session?.commitEditing(groupUndo: true)
                        workbook.finishAutosave()
                    }
                    pending.syncFromDocument()
                    if document.isDocumentEdited,
                       self.tabState.activeTabID != pending.id,
                       !(self.tabState.isSplitView && self.tabState.secondaryTabID == pending.id) {
                        self.selectTab(pending.id)
                    }
                    let ok = await DocumentCloseProbe.canClose(document)
                    guard ok else {
                        pending.syncFromDocument()
                        self.updateWindowTitle()
                        return
                    }
                    reviewedRevisions[pending.id] = .some((document as? WorkbookDocument)?.session?.revision
                        ?? (document as? MarkdownDocument)?.revision ?? (document as? OfficeDocument)?.revision ?? (document as? SkyPDFDocument)?.revision)
                    continue
                }
                // 若前面已通过检查的工作簿在等待其他标签确认期间又被新编辑改动，重新纳入审核。
                var recheckNeeded = false
                for tab in self.tabState.tabs {
                    var revision: Int?
                    if let workbook = tab.document as? WorkbookDocument {
                        workbook.session?.commitEditing(groupUndo: true)
                        workbook.finishAutosave()
                        revision = workbook.session?.revision
                    } else if let markdown = tab.document as? MarkdownDocument {
                        markdown.editor?.commitText()
                        markdown.finishAutosave()
                        revision = markdown.revision
                    } else if let office = tab.document as? OfficeDocument {
                        office.commitInput()
                        office.saving?.flush()
                        revision = office.revision
                    } else if let pdf = tab.document as? SkyPDFDocument {
                        pdf.finishDraft()
                        revision = pdf.revision
                    }
                    if let recorded = reviewedRevisions[tab.id], recorded != revision {
                        reviewedRevisions.removeValue(forKey: tab.id)
                        recheckNeeded = true
                    }
                }
                if !recheckNeeded { break }
            }

            // 此处已无任何 await 挂起点：关闭全部已通过审核的标签与文档，然后直接关窗（sender.close 不重入 windowShouldClose）。
            let finalTabs = self.tabState.tabs
            for tab in finalTabs {
                let doc = tab.document
                self.removeTabRecord(tab.id)
                doc?.close()
            }
            sender.close()
        }
        return false
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        if let workbook = activeDocument as? WorkbookDocument, workbook.session?.isEditingLocked == true {
            return nil
        }
        return activeDocument?.undoManager
    }

    // 注意：NSDocument.save / saveAs / revertToSaved 在 AppKit 中的真实 ObjC selector 分别是
    // saveDocument: / saveDocumentAs: / revertDocumentToSaved:，必须显式绑定才能承接主菜单命令和 ⌘S。
    @objc(saveDocument:) func saveDocument(_ sender: Any?) { activeDocument?.save(sender) }
    @objc(saveDocumentAs:) func saveDocumentAs(_ sender: Any?) { activeDocument?.saveAs(sender) }
    @objc(revertDocumentToSaved:) func revertDocumentToSaved(_ sender: Any?) { activeDocument?.revertToSaved(sender) }
    @objc func showVersionHistory(_ sender: Any?) {
        (activeDocument as? WorkbookDocument)?.showVersionHistory(sender)
        (activeDocument as? MarkdownDocument)?.showVersionHistory(sender)
        (activeDocument as? OfficeDocument)?.showVersionHistory(sender)
    }

    @objc func exportPDF(_ sender: Any?) { (activeDocument as? SkyPDFDocument)?.exportPDF(sender) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(exportPDF(_:)):
            return (activeDocument as? SkyPDFDocument)?.tab?.isBusy == false
        case #selector(NSDocument.save(_:)), #selector(NSDocument.saveAs(_:)), #selector(NSDocument.revertToSaved(_:)):
            guard let doc = activeDocument else { return false }
            return doc.validateUserInterfaceItem(item)
        case #selector(WorkbookDocument.showVersionHistory(_:)):
            return activeDocument is WorkbookDocument || activeDocument is MarkdownDocument || (activeDocument as? OfficeDocument)?.saving != nil
        default:
            return true
        }
    }
}

// MARK: - 根视图控制器（AppKit 承载顶栏 SwiftUI、左侧栏 SwiftUI 和右侧动态文档 / 分屏容器）

/// 不设 private：整窗截图（WorkspaceSnapshot）拿同一个根视图控制器放进离屏窗口，拍的就是真窗口里的内容。
@MainActor
final class WorkspaceRootViewController: NSViewController {
    private let tabState: WorkspaceTabState
    private var sidebarWidthConstraint: NSLayoutConstraint?
    private var sidebarDivider: NSBox?
    private let contentHost = NSView()
    private lazy var homeController = NSHostingController(rootView: WorkspaceHomeView())
    private var installedControllers: [NSViewController] = []
    private var paneTabs: [(container: NSView, tab: WorkspaceTab)] = []

    init(tabState: WorkspaceTabState) {
        self.tabState = tabState
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = FileDropView(frame: NSRect(x: 0, y: 0, width: 1220, height: 760))
        root.wantsLayer = true
        root.layer?.backgroundColor = FolioTheme.paper.native.cgColor

        let tabBar = NSHostingView(rootView: WorkspaceTabBarView(tabState: tabState))
        let topRule = separator()
        let sidebar = NSHostingView(rootView: WorkspaceSidebarView(tabState: tabState))
        let verticalRule = separator()
        self.sidebarDivider = verticalRule

        for sub in [tabBar, topRule, sidebar, verticalRule, contentHost] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(sub)
        }

        let sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: 236)
        self.sidebarWidthConstraint = sidebarWidth

        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: root.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabBar.heightAnchor.constraint(equalToConstant: 40),

            topRule.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            topRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topRule.heightAnchor.constraint(equalToConstant: 1),

            sidebar.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebarWidth,

            verticalRule.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            verticalRule.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            verticalRule.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            verticalRule.widthAnchor.constraint(equalToConstant: 1),

            contentHost.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: verticalRule.trailingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        view = root
        syncContent()
    }

    func syncSidebarVisibility() {
        let collapsed = tabState.isSidebarCollapsed
        sidebarWidthConstraint?.constant = collapsed ? 0 : 236
        sidebarDivider?.isHidden = collapsed
    }

    func focusedTab(in window: NSWindow?) -> WorkspaceTab? {
        guard let responder = window?.firstResponder as? NSView else { return tabState.activeTab }
        var current: NSView? = responder
        while let view = current {
            if let match = paneTabs.first(where: { $0.container === view }) {
                return match.tab
            }
            current = view.superview
        }
        return tabState.activeTab
    }

    var hasActiveCellDraft: Bool {
        installedControllers.contains {
            ($0 as? WorkbookViewController)?.session.editing != nil || ($0 as? PDFViewController)?.isEditingText == true
        }
    }

    func focusPane(for tab: WorkspaceTab) {
        let pane = paneTabs.first { $0.tab.id == tab.id }?.container
        focusResponder(in: tab.viewController, fallbackPane: pane)
    }

    func syncContent(commitPendingEdits: Bool = true) {
        let desiredControllers: [NSViewController]
        if let primary = tabState.activeTab {
            if let secondary = tabState.secondaryTab {
                desiredControllers = [primary.viewController, secondary.viewController]
            } else {
                desiredControllers = [primary.viewController]
            }
        } else {
            desiredControllers = [homeController]
        }
        // 可见窗格集合与顺序完全未变（例如关闭或卸载了后台标签）时，不动当前视图与编辑器状态。
        if installedControllers.count == desiredControllers.count,
           zip(installedControllers, desiredControllers).allSatisfy({ $0 === $1 }) {
            return
        }

        if commitPendingEdits {
            let staying = Set(desiredControllers.map(ObjectIdentifier.init))
            // 仅对即将离开屏幕的工作簿提交格内未按回车的输入，不惊动仍停留在屏幕上的窗格。
            for child in installedControllers where !staying.contains(ObjectIdentifier(child)) {
                if let workbookVC = child as? WorkbookViewController {
                    view.window?.endEditing(for: nil)
                    workbookVC.session.commitEditing(groupUndo: true)
                }
                (child as? PDFViewController)?.finishEditing()
            }
        }
        for child in installedControllers {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        installedControllers.removeAll()
        paneTabs.removeAll()
        for subview in contentHost.subviews { subview.removeFromSuperview() }

        if let primary = tabState.activeTab {
            if let secondary = tabState.secondaryTab {
                let split = EvenSplitView()
                split.isVertical = true
                split.dividerStyle = .thin
                split.translatesAutoresizingMaskIntoConstraints = false
                contentHost.addSubview(split)
                NSLayoutConstraint.activate([
                    split.topAnchor.constraint(equalTo: contentHost.topAnchor),
                    split.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
                    split.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
                    split.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
                ])
                for tab in [primary, secondary] {
                    addChild(tab.viewController)
                    installedControllers.append(tab.viewController)
                    let pane = wrapDocumentPane(tab)
                    paneTabs.append((container: pane, tab: tab))
                    split.addArrangedSubview(pane)
                }
                split.adjustSubviews()
                focusPane(for: primary)
            } else {
                embedFull(primary.viewController)
                paneTabs.append((container: primary.viewController.view, tab: primary))
                focusPane(for: primary)
            }
        } else {
            embedFull(homeController)
        }
    }

    private func embedFull(_ controller: NSViewController) {
        addChild(controller)
        installedControllers.append(controller)
        let subview = controller.view
        subview.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(subview)
        NSLayoutConstraint.activate([
            subview.topAnchor.constraint(equalTo: contentHost.topAnchor),
            subview.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            subview.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            subview.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
        ])
    }

    private func wrapDocumentPane(_ tab: WorkspaceTab) -> NSView {
        let container = FocusablePaneView()
        let header = NSHostingView(rootView: SplitPaneHeader(
            tab: tab,
            focusPane: { WorkspaceWindowController.shared.focusPane(for: tab) },
            closeSplit: { WorkspaceWindowController.shared.toggleSplitView() }
        ))
        let docView = tab.viewController.view
        header.translatesAutoresizingMaskIntoConstraints = false
        docView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(header)
        container.addSubview(docView)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor),
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 26),
            docView.topAnchor.constraint(equalTo: header.bottomAnchor),
            docView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            docView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            docView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func focusResponder(in controller: NSViewController, fallbackPane: NSView? = nil) {
        if let workbookVC = controller as? WorkbookViewController, let spreadsheet = workbookVC.spreadsheet {
            // 若该工作簿保留着未提交的格内编辑草稿（例如被只读 MCP show 临时切离后用户切回），恢复编辑框焦点而非覆盖草稿。
            if let draft = workbookVC.session.editing, draft.sheetID == workbookVC.session.sheet.id {
                spreadsheet.editor.stringValue = draft.text
                spreadsheet.editor.isHidden = false
                spreadsheet.placeEditor()
                view.window?.makeFirstResponder(spreadsheet.editor)
                if let field = spreadsheet.editor.currentEditor() as? NSTextView {
                    field.selectedRange = NSRange(location: (spreadsheet.editor.stringValue as NSString).length, length: 0)
                }
            } else {
                view.window?.makeFirstResponder(spreadsheet)
            }
        } else if view.window?.makeFirstResponder(controller.view) != true, let fallbackPane {
            // 预览控件等根视图默认不接收 firstResponder 时，把焦点落到该窗格容器上，保证分屏焦点追踪准确指向目标文档。
            view.window?.makeFirstResponder(fallbackPane)
        }
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }
}

/// 新建的分屏两边各占一半。建的时候分栏还是零宽，之后被约束撑开时 NSSplitView 会把多出来的宽度全给一边
/// （一侧只剩约 260 点，2026-12-17 整窗截图发现），所以等第一次排版有了宽度再把分隔条放到正中；之后用户拖动不受影响。
final class EvenSplitView: NSSplitView {
    private var centered = false

    override func layout() {
        super.layout()
        guard !centered, arrangedSubviews.count == 2, bounds.width > dividerThickness else { return }
        centered = true
        setPosition((bounds.width - dividerThickness) / 2, ofDividerAt: 0)
    }
}

private final class FocusablePaneView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

private struct SplitPaneHeader: View {
    let tab: WorkspaceTab
    let focusPane: () -> Void
    let closeSplit: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: focusPane) {
                HStack(spacing: 6) {
                    FileTypeBadge(ext: tab.fileExtension, compact: true)
                    Text(tab.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(FolioTheme.ink.color)
                        .lineLimit(1)
                    if tab.isEdited {
                        Circle()
                            .fill(FolioTheme.accent.color)
                            .frame(width: 5, height: 5)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: closeSplit) {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 11))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Exit Split View"))
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FolioTheme.header.color)
    }
}

/// 顶部多标签栏（方案 B）：固定 Home 入口 + 已打开文档标签 + 新建 + 分屏切换。
/// 工作区弹窗统一挂在始终可见的顶栏上，避免切到文档标签或折叠侧边栏后弹窗无法呈现。
private struct WorkspaceTabBarView: View {
    let tabState: WorkspaceTabState
    @Bindable private var controller = WorkspaceController.shared

    var body: some View {
        HStack(spacing: 6) {
            Button {
                WorkspaceWindowController.shared.toggleSidebar()
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 13))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Toggle Sidebar (⌘\\)"))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    tabChip(
                        title: String(localized: "Home"),
                        ext: nil,
                        icon: "house",
                        isActive: tabState.activeTabID == nil,
                        isEdited: false,
                        close: nil
                    ) {
                        WorkspaceWindowController.shared.selectTab(nil)
                    }

                    ForEach(tabState.tabs) { tab in
                        tabChip(
                            title: tab.title,
                            ext: tab.fileExtension,
                            icon: nil,
                            isActive: tabState.activeTabID == tab.id,
                            isEdited: tab.isEdited,
                            close: { WorkspaceWindowController.shared.closeTab(tab.id) }
                        ) {
                            WorkspaceWindowController.shared.selectTab(tab.id)
                        }
                    }

                    Button {
                        WorkspaceController.shared.presentNewFile()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(FolioTheme.secondaryInk.color)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "New File (⌘N)"))
                }
            }

            Spacer(minLength: 4)

            if tabState.activeTabID != nil {
                Button {
                    WorkspaceWindowController.shared.toggleSplitView()
                } label: {
                    Label(String(localized: "Split"), systemImage: "rectangle.split.2x1")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .foregroundStyle(tabState.isSplitView ? Color.white : FolioTheme.ink.color)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(tabState.isSplitView ? FolioTheme.accent.color : FolioTheme.paper.color)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(FolioTheme.rule.color.opacity(0.6), lineWidth: tabState.isSplitView ? 0 : 0.75)
                        )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Compare two open files side by side (⌥⌘S)"))
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FolioTheme.header.color)
        .background {
            // 四个弹窗各自挂在独立的占位视图上，避免 SwiftUI 同一节点叠加多个 .sheet 时互相覆盖。
            Color.clear.sheet(isPresented: $controller.showingNewFile) { NewFileSheet() }
            Color.clear.sheet(isPresented: $controller.showingAddProject) { AddProjectSheet() }
            Color.clear.sheet(isPresented: $controller.showingAIConnections) { AIConnectionsSheet() }
            Color.clear.sheet(item: $controller.renamingProject) { project in RenameProjectSheet(project: project) }
        }
        .alert(String(localized: "SkyFolio"), isPresented: Binding(
            get: { controller.errorMessage != nil },
            set: { if !$0 { controller.errorMessage = nil } }
        )) {
            Button(String(localized: "OK")) {}
        } message: {
            Text(controller.errorMessage ?? "")
        }
    }

    private func tabChip(title: String, ext: String?, icon: String?, isActive: Bool, isEdited: Bool,
                         close: (() -> Void)?, action: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Button(action: action) {
                HStack(spacing: 5) {
                    if let icon {
                        Image(systemName: icon)
                            .font(.system(size: 11.5, weight: .semibold))
                    } else if let ext {
                        FileTypeBadge(ext: ext, compact: true)
                    }
                    Text(title)
                        .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                        .lineLimit(1)
                        .frame(maxWidth: 180, alignment: .leading)
                    if isEdited {
                        Circle()
                            .fill(FolioTheme.accent.color)
                            .frame(width: 5, height: 5)
                    }
                }
                .foregroundStyle(isActive ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
            }
            .buttonStyle(.plain)

            if let close {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.75))
                        .frame(width: 15, height: 15)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Close Tab (⌘W)"))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isActive ? FolioTheme.paper.color : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(FolioTheme.rule.color.opacity(isActive ? 0.65 : 0), lineWidth: 0.75)
        )
    }
}
