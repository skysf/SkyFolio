import AppKit
import SkyDocs
import SkySheetCore
import SkySheetFiles
import WebKit

/// 整窗截图：`SkySheet --snapshot-workspace 文件夹 --snapshot-output 图.png [--open "a.xlsx,b.md,c.docx"] [--active b.md|Home]
/// [--split "a.xlsx|b.md"] [--split-position 0.5] [--markdown-mode preview|source|split] [--sheet 名字] [--select C6] [--zoom 1.5]
/// [--size 1440x900] [--appearance aqua|dark] [--project-name 名字] [--ai-clients claudeCode,codex] [--app-icon 图.png]`。
/// 给 App Store 和官网拍真实的工作区窗口（单表截图 SnapshotRequest 只拍得到一张表）：左边项目栏（把文件夹登记成项目）、
/// 上面多个标签、表格、Markdown、Word、PDF、两个文件分屏。和单表截图一样从不上屏幕、不进 Dock、不抢焦点、只写新文件；
/// 参数都带「-」的原因也见 SnapshotRequest。
///
/// 作者截图时多半正开着正式版（Claude Code 经 MCP 连着它），所以这里不碰任何真实状态：
/// - 项目清单、最近打开记在临时目录里的 workspace.json（WorkspaceController.replaceStoreForTesting）；
/// - 版本历史、备份、恢复副本的根目录换到临时目录（SafetyFolders.applicationSupportOverride），打开文档时查的历史也是空的；
/// - 文档直接 `init(contentsOf:ofType:)`，不走 NSDocumentController 的打开流程：不进系统的「最近打开」、不挂自动保存；
/// - 不建 WorkspaceWindowController.shared（它读写窗口位置的 UserDefaults），把同一个根视图控制器放进离屏窗口，拍完核对；
/// - AI 连接卡片只显示 `--ai-clients` 点名的（AIClientDirectory.snapshotClients），不读别的 App 的配置，也不读写 UserDefaults；
/// - AppDelegate 在这个模式下不启动 MCP 桥（不占 socket）、不写恢复副本。
struct WorkspaceSnapshotRequest {
    let folder: URL
    let output: URL
    /// 按顺序打开成标签：相对项目文件夹的名字，或绝对路径。
    let open: [String]
    /// 前台标签：`--open` 里的一个，或 `Home`（主页）。不给就是最后打开的那个，和一个个打开时一样。
    let active: String?
    /// `左|右`：左边是前台标签，右边是分屏的另一侧。没在 `--open` 里的自动打开。
    let split: String?
    /// 分屏分隔条放在哪（0 到 1，占左右两侧总宽的比例），相当于用户拖了分隔条。不给就是 App 打开分屏时自己排的样子。
    let splitPosition: Double?
    let markdownMode: String?
    /// Word 标签画编辑那一页，不画系统预览。
    let showsWordEditor: Bool
    let sheetName: String?
    let selection: String?
    let zoom: Double?
    let size: NSSize
    let appearance: NSAppearance.Name?
    /// 项目栏里显示的项目名，默认是文件夹名。
    let projectName: String?
    /// AI 连接卡片里显示为已连接的客户端（逗号分隔，如 `claudeCode,codex`）。不给就显示没连接。
    let aiClients: String?
    /// 调试版不在 App 包里，系统给的是通用图标：截图时可以指定项目栏左上角的 App 图标。
    let appIcon: URL?

    init?(arguments: [String]) {
        let options = SnapshotOptions(arguments)
        guard let folder = options["--snapshot-workspace"], let output = options["--snapshot-output"] else { return nil }
        self.folder = URL(fileURLWithPath: folder, isDirectory: true)
        self.output = URL(fileURLWithPath: output)
        open = options["--open"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
        active = options["--active"]
        split = options["--split"]
        splitPosition = options["--split-position"].flatMap(Double.init)
        markdownMode = options["--markdown-mode"]
        showsWordEditor = options["--word-mode"] == "edit"
        sheetName = options["--sheet"]
        selection = options["--select"]
        zoom = options.zoom
        size = options.size(default: NSSize(width: 1440, height: 900))
        appearance = options.appearance
        projectName = options["--project-name"]
        aiClients = options["--ai-clients"]
        appIcon = options["--app-icon"].map { URL(fileURLWithPath: $0) }
    }

    /// 要打开的文件（`--open` 加上 `--split` 提到的，去重保序）、前台标签（nil 是主页）、分屏的另一侧。
    func layout() throws -> (files: [String], active: String?, secondary: String?) {
        var files: [String] = []
        for name in open where !files.contains(name) { files.append(name) }
        guard let split else {
            if let active, active.caseInsensitiveCompare("Home") == .orderedSame { return (files, nil, nil) }
            if let active, !files.contains(active) { throw WorkspaceSnapshotError.notOpened(active) }
            return (files, active ?? files.last, nil)
        }
        let sides = split.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard sides.count == 2, !sides[0].isEmpty, !sides[1].isEmpty, sides[0] != sides[1] else {
            throw WorkspaceSnapshotError.invalid("--split", split)
        }
        if let active, active != sides[0] { throw WorkspaceSnapshotError.invalid("--active", "\(active) (the split's left side is active)") }
        for side in sides where !files.contains(side) { files.append(side) }
        return (files, sides[0], sides[1])
    }

    func resolvedMarkdownMode() throws -> MarkdownEditorController.Mode? {
        guard let markdownMode else { return nil }
        guard let mode = MarkdownEditorController.Mode.allCases.first(where: { "\($0)" == markdownMode.lowercased() }) else {
            throw WorkspaceSnapshotError.invalid("--markdown-mode", markdownMode)
        }
        return mode
    }

    /// 认 `claudeCode`、`claude-code` 这样的写法，不分大小写。
    func resolvedAIClients() throws -> Set<AIClientKind> {
        let names = aiClients?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
        return try Set(names.map { name in
            let key = name.replacingOccurrences(of: "-", with: "").lowercased()
            guard let kind = AIClientKind.allCases.first(where: { $0.rawValue.lowercased() == key }) else {
                throw WorkspaceSnapshotError.invalid("--ai-clients", "\(name); known: \(AIClientKind.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            return kind
        })
    }
}

enum WorkspaceSnapshotError: Error, CustomStringConvertible {
    case invalid(String, String)
    case notOpened(String)
    case unsupported(String)
    case quickLook(String)
    case pageTimeout
    case touchedRealWindow

    var description: String {
        switch self {
        case .invalid(let option, let value): "invalid \(option): \(value)"
        case .notOpened(let name): "--active names a file that is not opened: \(name)"
        case .unsupported(let name): "not a spreadsheet, Markdown, Word, PowerPoint or PDF file: \(name)"
        case .quickLook(let name): "Quick Look produced no preview for \(name)"
        case .pageTimeout: "web previews did not finish loading"
        case .touchedRealWindow: "the real workspace window was created (it reads and writes window frames in UserDefaults)"
        }
    }
}

@MainActor
enum WorkspaceSnapshotRenderer {
    struct Shot {
        let bitmap: NSBitmapImageRep
        /// 用网页快照补上的区域（点，左上角为原点）。自检核对这些地方真有字，不是空白。
        let webRects: [NSRect]
    }

    static func run(_ request: WorkspaceSnapshotRequest) {
        Task { @MainActor in
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("skyfolio-workspace-snapshot-\(UUID().uuidString)", isDirectory: true)
            do {
                let shot = try await render(request, scratch: scratch)
                guard !WorkspaceWindowController.didCreateShared else { throw WorkspaceSnapshotError.touchedRealWindow }
                guard let png = shot.bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
                // 只写新文件（NewFile）：输出路径已经有东西就拒绝、以 1 退出，要重截先删掉旧图。
                try NewFile.write(png, to: request.output)
                try? FileManager.default.removeItem(at: scratch)
                print("snapshot written to \(request.output.path)")
                exit(0)
            } catch {
                try? FileManager.default.removeItem(at: scratch)
                FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8))
                exit(1)
            }
        }
    }

    /// 搭好整个工作区、画成位图。临时状态都放在 scratch 里，调用方负责删。
    static func render(_ request: WorkspaceSnapshotRequest, scratch: URL) async throws -> Shot {
        let layout = try request.layout()
        if let position = request.splitPosition, !(0...1).contains(position) {
            throw WorkspaceSnapshotError.invalid("--split-position", "\(position) (use 0 to 1)")
        }
        let markdownMode = try request.resolvedMarkdownMode()
        let clients = try request.resolvedAIClients()
        if let name = request.appearance { NSApp.appearance = NSAppearance(named: name) }
        if let icon = request.appIcon {
            guard let image = NSImage(contentsOf: icon) else { throw WorkspaceSnapshotError.invalid("--app-icon", icon.path) }
            NSApp.applicationIconImage = image
        }

        // 先隔离，再碰任何文档和工作区单例（见类型说明）。
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        SafetyFolders.applicationSupportOverride = scratch.appendingPathComponent("Application Support", isDirectory: true)
        AIClientDirectory.snapshotClients = clients
        let store = WorkspaceStore(catalogURL: scratch.appendingPathComponent("workspace.json"),
                                   localRootURL: scratch.appendingPathComponent("Local", isDirectory: true),
                                   iCloudRootURL: .some(nil))
        let workspace = WorkspaceController.shared
        workspace.replaceStoreForTesting(store)

        // 和项目扫描出来的路径一致（/tmp 这类符号链接解开），项目栏才认得出哪个是当前文件。
        let folder = request.folder.standardizedFileURL.resolvingSymlinksInPath()
        let project = try store.linkProjectFolder(url: folder, displayName: request.projectName)
        var tabs: [String: WorkspaceTab] = [:]
        for name in layout.files {
            let url = name.hasPrefix("/") ? URL(fileURLWithPath: name).standardizedFileURL.resolvingSymlinksInPath()
                : folder.appendingPathComponent(name)
            let visible = name == layout.active || name == layout.secondary
            tabs[name] = try await makeTab(url, visible: visible, request: request, scratch: scratch)
            workspace.recordOpen(url)
        }
        workspace.expandedProjects.insert(project.id)
        // 停在主页时主页列出这个项目的文件（selectSection 会去碰真窗口，这里直接设）。
        if layout.active == nil { workspace.section = .project(project.id) }
        workspace.refresh()
        await workspace.waitForScans()

        let tabState = WorkspaceTabState()
        tabState.tabs = layout.files.compactMap { tabs[$0] }
        tabState.activeTabID = layout.active.flatMap { tabs[$0]?.id }
        let rootController = WorkspaceRootViewController(tabState: tabState)
        let window = OffscreenWindow.make(rootController, size: request.size)
        try await settle(window)
        // 分屏和用户一样在排好版的窗口里打开，走 toggleSplitView / openInSplit 同一个 syncContent：左右多宽由 App 自己定
        // （2026-12-17 实测一侧会被挤到最窄，记在 TODO 第四节），要对半分用 --split-position，相当于拖分隔条。
        if let secondary = layout.secondary.flatMap({ tabs[$0] }) {
            tabState.secondaryTabID = secondary.id
            tabState.isSplitView = true
            rootController.syncContent(commitPendingEdits: false)
            try await settle(window)
            // 最外层的 NSSplitView 是工作区分屏（Markdown 自己的并排在它里面）。
            if let position = request.splitPosition, let split = firstSplitView(in: rootController.view) {
                split.setPosition(split.bounds.width * position, ofDividerAt: 0)
                try await settle(window)
            }
        }
        // Markdown 的并排要等窗口排好才有宽度可分（setMode 按当时的宽度把分隔条放在正中），所以排完再切。
        if let markdownMode {
            for tab in tabState.tabs { (tab.viewController as? MarkdownEditorController)?.setMode(markdownMode) }
            try await settle(window)
        }
        guard let root = window.contentView else { throw CocoaError(.fileWriteUnknown) }
        // PDF 的页面在后台画，画好了再拍。
        for tab in [tabState.activeTab, tabState.secondaryTab] { await (tab?.document as? SkyPDFDocument)?.session?.waitUntilDrawn() }
        let pages = webViews(in: root)
        try await waitForPages(pages)
        try await settle(window)
        guard let bitmap = OffscreenWindow.render(window) else { throw CocoaError(.fileWriteUnknown) }
        let rects = try await composite(pages, into: bitmap, root: root)
        return Shot(bitmap: bitmap, webRects: rects)
    }

    private static func makeTab(_ url: URL, visible: Bool, request: WorkspaceSnapshotRequest,
                                scratch: URL) async throws -> WorkspaceTab {
        guard let kind = DocumentKind(url: url), let type = kind.contentType(for: url.pathExtension) else {
            throw WorkspaceSnapshotError.unsupported(url.lastPathComponent)
        }
        switch kind {
        case .xlsx, .csv:
            // 和 WorkbookDocument.makeWindowControllers 一样建会话，只是不接自动保存、不接撤销（不会去更新真窗口的标签）。
            let document = try WorkbookDocument(contentsOf: url, ofType: type)
            guard let loaded = document.loaded else { throw CocoaError(.fileReadUnknown) }
            let session = SheetSession(workbook: loaded.workbook, recalcCache: loaded.recalcCache)
            document.session = session
            session.saveState = document.settled(.unchanged)
            if let name = request.sheetName, let index = loaded.workbook.sheetIndex(named: name) { session.showSheet(index) }
            if let zoom = request.zoom { session.setZoom(zoom) }
            if let range = request.selection.flatMap({ CellRange.parse($0) }) { session.select(range) }
            return WorkspaceTab(document: document, viewController: WorkbookViewController(session: session))
        case .markdown:
            let document = try MarkdownDocument(contentsOf: url, ofType: type)
            guard let editor = document.makeSnapshotEditor() else { throw DocumentReadError.unreadableText }
            return WorkspaceTab(document: document, viewController: editor)
        case .word, .slides:
            let document: OfficeDocument = kind == .slides ? try SlideDocument(contentsOf: url, ofType: type) : try WordDocument(contentsOf: url, ofType: type)
            if request.showsWordEditor, let tab = document.makeTab() {
                tab.mode = .edit
                return WorkspaceTab(document: document, viewController: OfficeViewController(tab: tab))
            }
            let controller = NSViewController()
            // 只给看得见的 Word 标签跑 Quick Look；后台标签不画。
            controller.view = visible ? try await QuickLookSnapshotPage.webView(for: url, scratch: scratch) : NSView()
            return WorkspaceTab(document: document, viewController: controller)
        case .pdf:
            // 不存草稿：截图不改任何东西（草稿的根目录这时也在临时目录里）。
            let document = try SkyPDFDocument(contentsOf: url, ofType: type)
            guard document.prepareSession(savingDrafts: false), let tab = document.tab else { throw CocoaError(.fileReadUnknown) }
            return WorkspaceTab(document: document, viewController: PDFViewController(tab: tab))
        }
    }

    /// 窗口不在屏幕上，系统不会自己来画：让 SwiftUI、自动布局和项目扫描的回调跑完。和 OffscreenWindow.settle 一个意思，
    /// 但这里在 async 里等，不嵌套 run loop（嵌套的话 WebKit 的回调进不来，网页一直在加载）。
    private static func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()
    }

    private static func firstSplitView(in view: NSView) -> NSSplitView? {
        var queue = [view]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let split = next as? NSSplitView { return split }
            queue += next.subviews
        }
        return nil
    }

    private static func webViews(in view: NSView) -> [WKWebView] {
        if let web = view as? WKWebView {
            return web.isHiddenOrHasHiddenAncestor || web.bounds.isEmpty ? [] : [web]
        }
        return view.subviews.flatMap(webViews(in:))
    }

    private static func waitForPages(_ pages: [WKWebView]) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while pages.contains(where: { $0.isLoading || $0.estimatedProgress < 1 }) {
            guard ContinuousClock.now < deadline else { throw WorkspaceSnapshotError.pageTimeout }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// WKWebView 在另一个进程里画，cacheDisplay 拍到的是一块空白：等网页排完版，用 takeSnapshot 拿到它自己画的图，
    /// 再盖到整窗位图里同一个位置。
    private static func composite(_ pages: [WKWebView], into bitmap: NSBitmapImageRep, root: NSView) async throws -> [NSRect] {
        var rects: [NSRect] = []
        for web in pages {
            let image = try await web.takeSnapshot(configuration: nil)
            // 位图的坐标原点在左下角；root 是翻转的话先翻过来。
            func bottomLeft(_ rect: NSRect) -> NSRect {
                let converted = root.convert(rect, from: web)
                guard root.isFlipped else { return converted }
                return NSRect(x: converted.minX, y: root.bounds.height - converted.maxY, width: converted.width, height: converted.height)
            }
            let frame = bottomLeft(web.bounds)
            let visible = bottomLeft(web.visibleRect)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSBezierPath(rect: visible).addClip()
            image.draw(in: frame, from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            rects.append(NSRect(x: visible.minX, y: root.bounds.height - visible.maxY, width: visible.width, height: visible.height))
        }
        return rects
    }
}

/// Word 在 App 里是系统 Quick Look（QLPreviewView，ReadOnlyDocument.makeWindowControllers）：它在另一个进程里画，
/// cacheDisplay 和 takeSnapshot 都拿不到像素。截图时请 Quick Look 把同一个文件转成它自己显示用的 HTML
/// （`qlmanage -p -o`：只写临时目录、不显示任何东西），放进同样大小的 WKWebView，再和 Markdown 预览一样拍。
/// 所以 Word 窗格里是 Quick Look 生成的同一份内容，但不是 QLPreviewView 本身：页边、居中方式可能和真窗口略有出入。
@MainActor
enum QuickLookSnapshotPage {
    static func webView(for file: URL, scratch: URL) async throws -> WKWebView {
        let folder = scratch.appendingPathComponent("Quick Look \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = await ChildProcess.exitStatus(URL(fileURLWithPath: "/usr/bin/qlmanage"), ["-p", "-o", folder.path, file.path])
        let preview = folder.appendingPathComponent(file.lastPathComponent + ".qlpreview", isDirectory: true)
        guard var html = try? String(contentsOf: preview.appendingPathComponent("Preview.html"), encoding: .utf8) else {
            throw WorkspaceSnapshotError.quickLook(file.lastPathComponent)
        }
        let plist = (try? Data(contentsOf: preview.appendingPathComponent("PreviewProperties.plist"))) ?? Data()
        let properties = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any] ?? [:]
        // 文档里的图片在属性表里，HTML 用 cid: 引用：写成文件，换成相对路径。
        let attachments = properties["Attachments"] as? [String: [String: Any]] ?? [:]
        for (index, name) in attachments.keys.sorted().enumerated() {
            guard let data = attachments[name]?["DataRepresentation"] as? Data else { continue }
            let fileName = "attachment-\(index)"
            try data.write(to: preview.appendingPathComponent(fileName))
            html = html.replacingOccurrences(of: "cid:\(name)", with: fileName)
        }
        // Quick Look 要求内容居中（CenterContent）时，页面在视图里水平居中。生成的样式用三重类名把 body 的左边距钉成 0，
        // 所以要 !important。
        if properties["CenterContent"] as? Bool == true, let head = html.range(of: "</head>") {
            html.insert(contentsOf: "<style>body{width:fit-content;margin-left:auto!important;margin-right:auto!important}</style>",
                        at: head.lowerBound)
        }
        let page = preview.appendingPathComponent("Snapshot.html")
        try Data(html.utf8).write(to: page)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.loadFileURL(page, allowingReadAccessTo: preview)
        return web
    }
}
