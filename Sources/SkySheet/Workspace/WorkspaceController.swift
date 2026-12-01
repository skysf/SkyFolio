import AppKit
import Darwin
import Foundation
import Observation
import SkyDocs
import SkySheetFiles

/// Mac 工作区主页和侧边栏的状态中心：管项目清单、最近打开、置顶、类型筛选、搜索、新建文件和项目弹窗。
@MainActor
@Observable
final class WorkspaceController {
    static let shared = WorkspaceController()

    enum Section: Hashable {
        case recent
        case pinned
        case project(UUID)
    }

    enum ViewMode: String, CaseIterable {
        case list
        case grid
    }

    private(set) var store: WorkspaceStore
    var section: Section = .recent
    var subfolder: String?
    var category: WorkspaceFileCategory = .all
    var viewMode: ViewMode = .list
    var searchText = ""
    var expandedProjects: Set<UUID> = []

    var showingNewFile = false
    var newFilePresetKind: CreatableFileKind = .xlsx
    var showingAddProject = false
    var showingAIConnections = false
    var renamingProject: WorkspaceProject?
    var statusNotice: String?
    var errorMessage: String?

    private(set) var projects: [WorkspaceProject] = []
    private(set) var recents: [WorkspaceFileEntry] = []
    private(set) var projectFiles: [UUID: [WorkspaceFileEntry]] = [:]
    private(set) var currentEntries: [WorkspaceFileEntry] = []
    private(set) var activeFolderError: String?
    private(set) var defaultStorage: WorkspaceStorageKind = .local
    private(set) var mcpAccessLevel: MCPProjectAccessLevel = .l2
    private(set) var isICloudAvailable = false
    private(set) var iCloudStorageLabel: String = WorkspaceStorageKind.iCloud.label

    /// 当前项目（及子目录）的非递归浏览缓存，由后台扫描更新，避免主线程同步扫盘。
    @ObservationIgnored private var activeFolderEntries: [WorkspaceFileEntry] = []
    @ObservationIgnored private var activeFolderKey: (UUID, String?)?
    @ObservationIgnored private var recentsScanTask: Task<Void, Never>?
    @ObservationIgnored private var projectScanTask: Task<Void, Never>?
    @ObservationIgnored private var folderScanTask: Task<Void, Never>?
    @ObservationIgnored private var recentsGeneration = 0
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var folderGeneration = 0
    @ObservationIgnored private var isIsolatedForTesting = false

    private init(store: WorkspaceStore? = nil) {
        if let store {
            self.store = store
        } else if !WorkspaceWindowController.usesUnifiedWindow {
            // 后台自检/截图/测速模式绝不读写用户的真实 workspace.json，也不扫描真实用户目录。
            let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("skyfolio-headless-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            self.store = WorkspaceStore(
                catalogURL: tempRoot.appendingPathComponent("workspace.json"),
                localRootURL: tempRoot.appendingPathComponent("Local", isDirectory: true),
                iCloudRootURL: .some(nil)
            )
        } else {
            self.store = WorkspaceStore()
        }
        self.isICloudAvailable = self.store.isICloudAvailable
        self.iCloudStorageLabel = self.store.iCloudStorageLabel
        if WorkspaceWindowController.usesUnifiedWindow {
            refresh()
            if let first = projects.first { expandedProjects.insert(first.id) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let targetStore = self.store
                _ = await targetStore.probeICloudRoot()
                guard self.store === targetStore else { return }
                self.isICloudAvailable = targetStore.isICloudAvailable
                self.iCloudStorageLabel = targetStore.iCloudStorageLabel
                self.refreshRecentsAndCatalog()
            }
        } else {
            refreshRecentsAndCatalog()
        }
    }

    /// 供自检隔离测试工作区状态，不污染用户的真实配置目录。
    func replaceStoreForTesting(_ testStore: WorkspaceStore) {
        recentsScanTask?.cancel()
        projectScanTask?.cancel()
        folderScanTask?.cancel()
        isIsolatedForTesting = true
        store = testStore
        isICloudAvailable = testStore.isICloudAvailable
        iCloudStorageLabel = testStore.iCloudStorageLabel
        section = .recent
        subfolder = nil
        searchText = ""
        category = .all
        recents = []
        projectFiles = [:]
        activeFolderEntries = []
        activeFolderKey = nil
        activeFolderError = nil
        refresh()
    }

    /// 供自检等待后台目录扫描完成。
    func waitForScans() async {
        await recentsScanTask?.value
        await projectScanTask?.value
        await folderScanTask?.value
    }

    var activeProject: WorkspaceProject? {
        guard case .project(let id) = section else { return nil }
        return projects.first { $0.id == id }
    }

    var pinnedCount: Int { recents.filter(\.pinned).count }

    /// 刷新目录元数据并异步更新项目文件树；不阻塞界面主线程。
    func refresh() {
        refreshRecentsAndCatalog()
        scheduleProjectScan()
    }

    /// 轻量刷新：同步内存目录快照和置顶标记，并把最近文件的书签解析与磁盘元数据查询放到后台线程，避免慢速卷拖住主线程。
    func refreshRecentsAndCatalog() {
        let snap = store.snapshot
        projects = snap.projects
        defaultStorage = snap.defaultStorage
        mcpAccessLevel = snap.mcpAccessLevel

        let validIDs = Set(projects.map(\.id))
        projectFiles = projectFiles.filter { validIDs.contains($0.key) }

        let pinnedPaths = Set(snap.recents.filter(\.pinned).map(\.path))
        if !recents.isEmpty {
            recents = recents.map { Self.withPinned($0, pinnedPaths.contains($0.id)) }
        }
        if !projectFiles.isEmpty {
            var updated: [UUID: [WorkspaceFileEntry]] = [:]
            for (id, list) in projectFiles {
                updated[id] = list.map { Self.withPinned($0, pinnedPaths.contains($0.id)) }
            }
            projectFiles = updated
        }
        if !activeFolderEntries.isEmpty {
            activeFolderEntries = activeFolderEntries.map {
                $0.isFolder ? $0 : Self.withPinned($0, pinnedPaths.contains($0.id))
            }
        }

        if case .project(let id) = section, !validIDs.contains(id) {
            section = .recent
            subfolder = nil
            activeFolderEntries = []
            activeFolderKey = nil
            activeFolderError = nil
        }
        rebuildCurrentEntries()
        scheduleRecentsScan()
    }

    func selectSection(_ next: Section) {
        section = next
        subfolder = nil
        activeFolderError = nil
        if case .project(let id) = next {
            expandedProjects.insert(id)
            scheduleActiveFolderScan()
        } else {
            folderScanTask?.cancel()
            activeFolderEntries = []
            activeFolderKey = nil
        }
        WorkspaceWindowController.shared.showHomeTab()
        rebuildCurrentEntries()
    }

    func openSubfolder(_ name: String?) {
        subfolder = name
        activeFolderError = nil
        scheduleActiveFolderScan()
        rebuildCurrentEntries()
    }

    func updateFilter() {
        rebuildCurrentEntries()
    }

    func count(for target: WorkspaceFileCategory) -> Int {
        let base: [WorkspaceFileEntry] = switch section {
        case .recent: recents
        case .pinned: recents.filter(\.pinned)
        case .project(let id): projectFiles[id] ?? []
        }
        if target == .all { return base.count }
        return base.filter { $0.category == target }.count
    }

    func recordOpen(_ url: URL) {
        guard WorkspaceWindowController.usesUnifiedWindow || isIsolatedForTesting else { return }
        let bookmark = WorkspaceStore.makeBookmark(for: url)
        store.recordOpen(url: url, bookmark: bookmark)
        refreshRecentsAndCatalog()
        // 只有打开的文件属于某个项目且尚不在缓存树中（例如刚新建）时，才在后台刷新项目树。
        if let project = store.owningProject(for: url) {
            let path = url.standardizedFileURL.path
            let cached = projectFiles[project.id] ?? []
            if !cached.contains(where: { $0.id == path }) {
                scheduleProjectScan()
            }
        }
    }

    func togglePin(_ url: URL) {
        let bookmark = WorkspaceStore.makeBookmark(for: url)
        _ = store.togglePin(url: url, bookmark: bookmark)
        refreshRecentsAndCatalog()
    }

    func setDefaultStorage(_ storage: WorkspaceStorageKind) {
        do {
            try store.setDefaultStorage(storage)
            refreshRecentsAndCatalog()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setMCPAccessLevel(_ level: MCPProjectAccessLevel) {
        do {
            try store.setMCPAccessLevel(level)
            refreshRecentsAndCatalog()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openEntry(_ entry: WorkspaceFileEntry, inSplit: Bool = false) {
        // 打开缓存的项目条目之前重新核验项目根目录身份和路径边界，避免目录被掉包后打开替代文件。
        if let projectID = entry.projectID {
            guard let project = projects.first(where: { $0.id == projectID }) else {
                refresh()
                return
            }
            do {
                _ = try store.verifyProjectRoot(project)
                guard store.isURL(entry.url, inside: project) else {
                    throw WorkspaceError.outsideProject
                }
            } catch {
                errorMessage = error.localizedDescription
                refresh()
                return
            }
        }
        if entry.isFolder {
            let nextSub: String
            if let existing = subfolder, !existing.isEmpty {
                nextSub = existing + "/" + entry.name
            } else {
                nextSub = entry.name
            }
            openSubfolder(nextSub)
            return
        }
        if entry.isPlannedFormat {
            NSWorkspace.shared.open(entry.url)
            statusNotice = String(localized: "Opened \(entry.name) in the default system app. Built-in Slides preview is planned.")
            return
        }
        openFile(url: entry.url, inSplit: inSplit)
    }

    func openFile(url: URL, inSplit: Bool = false) {
        // 打开分屏前记住原先正在查看的标签，避免新文档激活后分屏错配到其他标签。
        let previousTabID = inSplit
            ? (WorkspaceWindowController.shared.focusedTab?.id ?? WorkspaceWindowController.shared.tabState.activeTabID)
            : nil
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { document, _, error in
            Task { @MainActor in
                if let error {
                    // 统一交给工作区顶栏的 .alert 呈现一次错误提示，避免同时弹 NSApp.presentError 造成重复报错。
                    self.errorMessage = error.localizedDescription
                    return
                }
                self.recordOpen(url)
                if inSplit, let document {
                    WorkspaceWindowController.shared.openInSplit(document, alongside: previousTabID)
                }
            }
        }
    }

    func openSystemFilePanel() {
        NSDocumentController.shared.openDocument(nil)
    }

    func presentNewFile(kind: CreatableFileKind = .xlsx) {
        newFilePresetKind = kind
        showingNewFile = true
        WorkspaceWindowController.shared.ensureWindowVisible()
    }

    func createFile(kind: CreatableFileKind, name: String, projectID: UUID?, storage: WorkspaceStorageKind) {
        do {
            let created: URL
            if let projectID {
                // 明确指定了项目但该项目已被取消登记时，拒绝静默回落到独立默认目录，提示用户重选位置。
                guard let project = projects.first(where: { $0.id == projectID }) else {
                    errorMessage = String(localized: "The selected project is no longer registered in SkyFolio. Choose another location.")
                    refresh()
                    return
                }
                // 只在目标项目仍是当前浏览的项目时沿用当前子目录，并通过核验后的目录描述符原子写入。
                let targetSubfolder = (projectID == activeProject?.id && subfolder?.isEmpty == false) ? subfolder : nil
                let (dirFD, verifiedURL) = try store.openVerifiedDirectoryFD(
                    in: project,
                    subfolder: targetSubfolder,
                    createMissingSubfolders: false
                )
                defer { close(dirFD) }
                let fileName: String
                if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let first = try BlankFileCreator.normalizedFileName(kind.defaultBaseName, kind: kind)
                    let stem = (first as NSString).deletingPathExtension
                    let ext = (first as NSString).pathExtension
                    var attempt = first
                    var index = 2
                    while FileManager.default.fileExists(atPath: verifiedURL.appendingPathComponent(attempt).path) {
                        attempt = "\(stem) \(index).\(ext)"
                        index += 1
                    }
                    fileName = attempt
                } else {
                    fileName = name
                }
                created = try BlankFileCreator.createVerified(
                    kind: kind,
                    named: fileName,
                    inDirectoryFD: dirFD,
                    directoryURL: verifiedURL
                ).url
            } else {
                guard let root = store.defaultFolder(for: storage) else {
                    errorMessage = WorkspaceError.icloudUnavailable.localizedDescription
                    return
                }
                try? store.setDefaultStorage(storage)
                if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    created = try BlankFileCreator.createUnique(kind: kind, baseName: kind.defaultBaseName, in: root)
                } else {
                    created = try BlankFileCreator.create(kind: kind, named: name, in: root)
                }
            }
            showingNewFile = false
            recordOpen(created)
            openFile(url: created)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func createProject(name: String, storage: WorkspaceStorageKind) {
        do {
            let project = try store.createProjectFolder(name: name, storage: storage)
            showingAddProject = false
            refresh()
            selectSection(.project(project.id))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func linkExistingFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Add Project")
        panel.message = String(localized: "Choose a local or iCloud Drive folder to add as a SkyFolio project.")
        if let window = WorkspaceWindowController.shared.window, window.isVisible {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in self.linkProjectFolder(url) }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            linkProjectFolder(url)
        }
    }

    func linkProjectFolder(_ url: URL) {
        do {
            let project = try store.linkProjectFolder(url: url)
            showingAddProject = false
            refresh()
            selectSection(.project(project.id))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func renameProject(_ project: WorkspaceProject, to newName: String) {
        do {
            _ = try store.renameProject(id: project.id, newName: newName)
            renamingProject = nil
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func unlinkProject(_ project: WorkspaceProject) {
        do {
            try store.removeProject(id: project.id)
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 项目目录被移动或替换导致失效时，让用户通过系统目录选择器显式重新授权目录身份。
    func relinkProjectPanel(_ project: WorkspaceProject) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Re-link Folder")
        panel.message = String(localized: "Choose the folder to re-link for project \(project.name).")
        let applySelection: @MainActor (URL) -> Void = { url in
            do {
                _ = try self.store.reauthorizeProject(id: project.id, url: url)
                self.subfolder = nil
                self.activeFolderError = nil
                self.refresh()
                self.scheduleActiveFolderScan()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
        if let window = WorkspaceWindowController.shared.window, window.isVisible {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in applySelection(url) }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            applySelection(url)
        }
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - 后台项目扫描与内存筛选

    private func scheduleRecentsScan() {
        recentsScanTask?.cancel()
        recentsGeneration += 1
        let generation = recentsGeneration
        let targetStore = store
        recentsScanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let list = targetStore.listRecents(pinnedOnly: false)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.recentsGeneration == generation, self.store === targetStore else { return }
                self.recents = list
                self.rebuildCurrentEntries()
            }
        }
    }

    private func scheduleProjectScan() {
        projectScanTask?.cancel()
        scanGeneration += 1
        let generation = scanGeneration
        let targetStore = store
        let targetProjects = projects
        let activeProj = activeProject
        let activeSub = subfolder

        projectScanTask = Task.detached(priority: .utility) { [weak self] in
            var filesByProject: [UUID: [WorkspaceFileEntry]] = [:]
            for project in targetProjects {
                if Task.isCancelled { return }
                let scanned = (try? targetStore.scanEntries(in: project, recursive: true).entries) ?? []
                filesByProject[project.id] = scanned.filter { !$0.isFolder }
            }
            var folderOutcome: Result<[WorkspaceFileEntry], Error>?
            if let activeProj, !Task.isCancelled {
                folderOutcome = Result { try targetStore.scanEntries(in: activeProj, subfolder: activeSub, recursive: false).entries }
            }
            guard !Task.isCancelled else { return }
            let finalFiles = filesByProject
            let finalOutcome = folderOutcome
            await MainActor.run { [weak self] in
                guard let self, self.scanGeneration == generation, self.store === targetStore else { return }
                self.projectFiles = finalFiles
                if let activeProj, self.activeProject?.id == activeProj.id, self.subfolder == activeSub, let finalOutcome {
                    switch finalOutcome {
                    case .success(let entries):
                        self.activeFolderEntries = entries
                        self.activeFolderError = nil
                    case .failure(let error):
                        self.activeFolderEntries = []
                        self.activeFolderError = error.localizedDescription
                    }
                    self.activeFolderKey = (activeProj.id, activeSub)
                }
                self.rebuildCurrentEntries()
            }
        }
    }

    private func scheduleActiveFolderScan() {
        folderScanTask?.cancel()
        guard let project = activeProject else {
            activeFolderEntries = []
            activeFolderKey = nil
            activeFolderError = nil
            return
        }
        folderGeneration += 1
        let generation = folderGeneration
        let targetStore = store
        let targetSub = subfolder

        // 浏览项目时同时在后台刷新该项目的当前层级列表和递归索引，避免 Finder/iCloud 新增文件在切换筛选或搜索时消失；
        // 目录失效、未挂载或无权限读取时保留具体错误，不伪装成空项目。
        folderScanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let folderOutcome = Result { try targetStore.scanEntries(in: project, subfolder: targetSub, recursive: false).entries }
            let recursiveFiles = (try? targetStore.scanEntries(in: project, recursive: true).entries.filter { !$0.isFolder }) ?? []
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.folderGeneration == generation, self.store === targetStore,
                      self.activeProject?.id == project.id, self.subfolder == targetSub else { return }
                switch folderOutcome {
                case .success(let entries):
                    self.activeFolderEntries = entries
                    self.activeFolderError = nil
                case .failure(let error):
                    self.activeFolderEntries = []
                    self.activeFolderError = error.localizedDescription
                }
                self.activeFolderKey = (project.id, targetSub)
                self.projectFiles[project.id] = recursiveFiles
                self.rebuildCurrentEntries()
            }
        }
    }

    private func rebuildCurrentEntries() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list: [WorkspaceFileEntry]
        switch section {
        case .recent:
            list = recents
        case .pinned:
            list = recents.filter(\.pinned)
        case .project(let id):
            guard projects.contains(where: { $0.id == id }) else {
                currentEntries = []
                return
            }
            let recursive = !query.isEmpty || category != .all
            if recursive {
                list = projectFiles[id] ?? []
            } else if activeFolderKey?.0 == id, activeFolderKey?.1 == subfolder {
                list = activeFolderEntries
            } else {
                list = []
            }
        }

        if category != .all {
            list = list.filter { !$0.isFolder && $0.category == category }
        }
        if !query.isEmpty {
            list = list.filter {
                $0.name.lowercased().contains(query) || $0.folderLabel.lowercased().contains(query)
            }
        }
        currentEntries = list
    }

    private static func withPinned(_ entry: WorkspaceFileEntry, _ pinned: Bool) -> WorkspaceFileEntry {
        guard entry.pinned != pinned else { return entry }
        return WorkspaceFileEntry(
            url: entry.url,
            name: entry.name,
            fileExtension: entry.fileExtension,
            category: entry.category,
            documentKind: entry.documentKind,
            isFolder: entry.isFolder,
            projectID: entry.projectID,
            folderLabel: entry.folderLabel,
            storage: entry.storage,
            modifiedAt: entry.modifiedAt,
            fileSize: entry.fileSize,
            pinned: pinned,
            bookmark: entry.bookmark
        )
    }
}
